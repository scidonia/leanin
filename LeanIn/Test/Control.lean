module

public import Std
public import Std.Async.TCP
public import LeanIn
public import LeanIn.Sched.Basic
public import LeanIn.Sched.Executor
public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Multi
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.Net
public import LeanIn.Runtime.Scope
public import LeanIn.Runtime.Time
public import LeanIn.Runtime.Blocking
public import LeanIn.Test.Machines
public import LeanIn.Task.Sync
public import LeanIn.Task.Registry
public import LeanIn.Net.Transport
public import LeanIn.Net.Pipe
public import LeanIn.Net.Tcp
public import LeanIn.Net.Udp
public import LeanIn.Net.Process
public import LeanIn.Async.Service

public section

/-!
# Runtime controls for the bridge axioms

`LeanIn/Theory/Bridge.lean` asserts seven claims about the running `Std` primitives. An axiom nobody
checks is a liability, so each gets a control here — a test that distinguishes "the claim holds" from
"it does not".

Not all seven can be tested, and saying which is part of the point:

* **A1, A2, A5, A6, A7** are controlled below.
* **A3** (release requires ownership) cannot be *tested*, because violating it is undefined behaviour
  — the test would be the defect. It is discharged by reading `mutex.cpp` plus the standard, and the
  model expresses the constraint by having no transition for it.
* **A4** (spurious wakeups) cannot be *forced*: the implementation is permitted to wake spuriously, not
  obliged to. The control is therefore a tolerance test — a `waitUntil`-shaped loop must survive a
  wakeup it did not ask for — rather than an observation of one.
* **A6** (dedicated task ⇒ a new OS thread) is consumed by the blocking pool (D13) and is controlled
  below: a dedicated `Task` reads a value written before its spawn, reports a tid distinct from the
  caller's, and is `IO.wait`ed.
* The blocking pool's **promise-backed liveness witness** — `IO.Promise.new`/`resolve`/`result?` reached
  *directly* (D7's second primitive row, D13) — is controlled below too: `controlWitness` reads
  `IO.getTaskState` on the witness shape `spawnBlockingE` registers in `Hooks`.

Every control prints what it observed rather than only pass/fail, because A1 is a *race*: a lost update
is expected but not guaranteed on any given run, and a control that claimed otherwise would be lying.
-/

namespace LeanIn.Test

/-- **A2.** `tryLock` returns `false` on a held lock and `true` on a free one, and does not block
doing it.

The `tryLock` must come from a *different* thread than the holder: `std::mutex::try_lock` on a mutex
already locked by the calling thread is undefined behaviour, so the naive control would be the defect
it is meant to detect. -/
def controlTryLock : IO Unit := do
  let m ← Std.BaseMutex.new
  Std.BaseMutex.lock m
  let t₀ ← IO.monoNanosNow
  let held ← IO.asTask (do return (← Std.BaseMutex.tryLock m)) _root_.Task.Priority.dedicated
  let bHeld ← IO.wait held
  let t₁ ← IO.monoNanosNow
  Std.BaseMutex.unlock m
  let free ← IO.asTask (do return (← Std.BaseMutex.tryLock m)) _root_.Task.Priority.dedicated
  let bFree ← IO.wait free
  let heldOk := match bHeld with | .ok false => true | _ => false
  let freeOk := match bFree with | .ok true => true | _ => false
  IO.println s!"  A2  tryLock while held → false : {heldOk}"
  IO.println s!"  A2  tryLock while free → true  : {freeOk}"
  IO.println s!"  A2  the evidence for `true` is that it *returned* while the lock was held; the {t₁ - t₀} ns"
  IO.println s!"      it took is mostly the thread round-trip and proves nothing on its own"

/-- **A5.** A notification with no waiter is lost.

Issue `notifyOne` before anyone is waiting, then park a waiter and check — after a generous delay —
that it is still parked. Then `notifyAll` and check that it resumes. The first half is the claim; the
second half is the affirmative control, showing the machinery does wake a waiter when it is told to. -/
def controlNotifyLost (delayMs : UInt32) : IO Unit := do
  let m ← Std.BaseMutex.new
  let cv ← Std.Condvar.new
  Std.Condvar.notifyOne cv                    -- nobody is waiting: this one is lost
  let waiter ← IO.asTask (do
    Std.BaseMutex.lock m
    Std.Condvar.wait cv m
    Std.BaseMutex.unlock m) _root_.Task.Priority.dedicated
  IO.sleep delayMs
  let stillParked ← IO.getTaskState waiter
  Std.Condvar.notifyAll cv
  IO.sleep delayMs
  let resumed ← IO.getTaskState waiter
  IO.println s!"  A5  after a lost notify + {delayMs}ms, waiter is : {stillParked}"
  IO.println s!"      (`running` here means started-and-not-finished, i.e. still parked — a parked task"
  IO.println s!"       reports as `running` because its closure has been taken; see `object.cpp:1080`)"
  IO.println s!"  A5  after notifyAll + {delayMs}ms, waiter is        : {resumed}"

/-- **A7.** The monotone clock never goes backwards. -/
def controlClock (reads : Nat) : IO Unit := do
  let mut prev ← IO.monoNanosNow
  let mut regressions := 0
  let mut advances := 0
  for _ in List.range reads do
    let now ← IO.monoNanosNow
    if now < prev then regressions := regressions + 1
    if now > prev then advances := advances + 1
    prev := now
  IO.println s!"  A7  {reads} reads, {regressions} regressions, {advances} advances : monotone = {regressions == 0}"

/-- **A6.** A dedicated `Task` runs on a new OS thread, sees writes made before its spawn, and is joinable.

A value is written *before* the spawn, so seeing it in the task is the happens-before half of A6; the task's
tid differing from the caller's is "a new OS thread"; and `IO.wait` returning the task's result is the
joinable half. The pooling above the primitive — bounded *reuse* of such threads — is a different fact, read
at the work by SC12's off-carrier detector rather than here. -/
def controlDedicated : IO Unit := do
  let callerTid ← IO.getTID
  let before ← IO.mkRef (0 : Nat)
  before.set 42                                       -- written before the spawn
  let t ← IO.asTask (do
      let seen ← before.get
      let tid ← IO.getTID
      return (seen, tid)) _root_.Task.Priority.dedicated
  let r ← IO.wait t
  match r with
  | .ok (seen, tid) =>
    IO.println s!"  A6  caller tid={callerTid}  task tid={tid}  distinct = {callerTid != tid} (a new OS thread)"
    IO.println s!"  A6  value written before the spawn, read in the task : {seen} (happens-before = {seen == 42})"
    IO.println s!"  A6  IO.wait returned the task's result : joinable = true"
  | .error _ =>
    IO.println "  A6  the dedicated task failed"

/-- **The liveness witness.** `spawnBlockingE` registers a promise-backed stock `Task` in `Hooks`, built
with `IO.Promise.new`, `Promise.resolve` and `Promise.result?` reached *directly* (D7's second primitive
row, D13) — so those operations get a control here (the `A6` control above does not cover them).

The control reads `IO.getTaskState` on `(done.result?).map (fun _ => ()) (sync := true)`, the exact shape
`spawnBlockingE` registers (`LeanIn/Runtime/Blocking.lean:163-164`), at three points. Before `resolve` it
must not be `.finished`; after `resolve` it must be. The affirmative control is a *second* promise, never
resolved and kept live, whose witness stays not-`.finished` — so a reader stuck at either value is caught.
`waiting` and `running` are equivalent for promise-derived tasks (`Init/System/IO.lean:552-554`), so the
readings compare against `.finished` rather than a particular waiting state. The third reading is the
*dropped*-promise datum: a promise dropped without `resolve` settles its witness at `none`
(`Init/System/Promise.lean:29`). -/
def controlWitness : IO Unit := do
  let done ← IO.Promise.new (α := Unit)
  let witness := (done.result?).map (fun _ => ()) (sync := true)
  let before ← IO.getTaskState witness
  IO.println s!"  PW  witness before resolve : {before}  (not finished = {before != .finished})"
  done.resolve ()
  let after ← IO.getTaskState witness
  IO.println s!"  PW  witness after  resolve : {after}  (finished = {after == .finished})"
  -- Affirmative control: a promise never resolved stays not-`.finished` while it is kept live.
  -- `heldResolved` reads `held` *after* the state read, so the compiler cannot drop it before it.
  let held ← IO.Promise.new (α := Unit)
  let heldWitness := (held.result?).map (fun _ => ()) (sync := true)
  let heldState ← IO.getTaskState heldWitness
  let heldResolved ← IO.Promise.isResolved held
  IO.println s!"  PW  never-resolved, kept live : {heldState}  (not finished = {heldState != .finished}; resolved = {heldResolved})"
  -- The third reading: a promise dropped without `resolve` settles its witness at `none`.
  let droppedWitness : Task (Option Unit) ← (do
    let q ← IO.Promise.new (α := Unit)
    return q.result?)
  let droppedState ← IO.getTaskState droppedWitness
  let droppedValue ← IO.wait droppedWitness
  IO.println s!"  PW  dropped without resolve : {droppedState}  (finished = {droppedState == .finished}; value = {droppedValue})"

/-- **A1.** Mutual exclusion is load-bearing.

Four threads each increment a counter `iters` times. Unguarded, increments are lost to the race;
guarded, the total is exact.

The guarded half is the **affirmative control**: it shows the lock is doing the work, so the unguarded
loss is attributable to the missing lock rather than to the counter not existing. The unguarded half is
probabilistic — a race need not manifest — so the observed count is printed rather than asserted. -/
def controlMutualExclusion (threads iters : Nat) : IO (Nat × Nat) := do
  let r ← IO.mkRef (0 : Nat)
  let unguarded ← (List.range threads).mapM (fun _ => IO.asTask (do
      for _ in List.range iters do
        let v ← r.get
        r.set (v + 1)) _root_.Task.Priority.dedicated)
  for t in unguarded do let _ ← IO.wait t
  let raw ← r.get

  let m ← Std.Mutex.new (0 : Nat)
  let guarded ← (List.range threads).mapM (fun _ => IO.asTask (do
      for _ in List.range iters do
        m.atomically do set ((← get) + 1)) _root_.Task.Priority.dedicated)
  for t in guarded do let _ ← IO.wait t
  let exact ← m.atomically get

  let expected := threads * iters
  IO.println s!"  A1  {threads} threads x {iters} increments = {expected} expected"
  IO.println s!"  A1  unguarded → {raw}  ({if raw == expected then "no loss observed this run — a race need not manifest" else s!"{expected - raw} lost"})"
  IO.println s!"  A1  guarded   → {exact}  exact = {exact == expected}  (affirmative control)"
  return (raw, exact)

/-- **A4, as far as it can be controlled.** A wakeup that was never asked for must not corrupt a
`waitUntil`-shaped loop: the predicate is re-checked, so an unexpected resume just re-parks.

This does *not* observe a spurious wakeup — the implementation is permitted to wake spuriously, not
obliged to. It shows the shape the theory demands is the shape that tolerates one. -/
def controlPredicateRecheck (delayMs : UInt32) : IO Unit := do
  let m ← Std.BaseMutex.new
  let cv ← Std.Condvar.new
  let ready ← IO.mkRef false
  let waiter ← IO.asTask (do
    Std.BaseMutex.lock m
    Std.Condvar.waitUntil cv m (do return (← ready.get))
    Std.BaseMutex.unlock m) _root_.Task.Priority.dedicated
  IO.sleep delayMs
  Std.Condvar.notifyAll cv                    -- wakes it, but the predicate is still false
  IO.sleep delayMs
  let afterEmptyWake ← IO.getTaskState waiter
  ready.set true
  Std.Condvar.notifyAll cv
  IO.sleep delayMs
  let afterRealWake ← IO.getTaskState waiter
  IO.println s!"  A4  after a wake with the predicate false : {afterEmptyWake}  (re-parked = correct)"
  IO.println s!"  A4  after the predicate becomes true      : {afterRealWake}"

/-- **SC1 — the awaiter yields to a sibling on the invoking caller before the gated wake.**

One `blockOn` on the invoking thread. The awaited body and the sibling are both polled on that same
caller — the single-carrier claim — while the completion is a stock `Task` completing on a pool worker,
which is the *native* waker and must be a different thread. The gate is a mutex/condvar handshake
between the sibling and that completion, so the order is not decided by elapsed time.

The events are appended by the actor that caused them, where it occurred, and nothing retypes them from
a desired result: the awaiter appends `await-registered` on its first poll, the sibling appends its two,
and the completion's continuation appends the last when it resumes. -/
def executorSingle : IO UInt32 := do
  let q ← Sched.Queue.new
  let events ← IO.mkRef ([] : List String)
  let record (e : String) : IO Unit := events.modify (· ++ [e])
  let value ← IO.mkRef (0 : Nat)
  let callerTid ← IO.getTID
  let bodyTid ← IO.mkRef (0 : UInt64)
  let siblingTid ← IO.mkRef (0 : UInt64)
  let wakerTid ← IO.mkRef (0 : UInt64)
  let finished ← IO.mkRef false
  let gate ← Std.Mutex.new false
  let gateCv ← Std.Condvar.new
  -- The fake completion: a stock Task that blocks until the gate is released, then returns a value.
  let completion ← IO.asTask (do
    gate.atomicallyOnce gateCv (pred := do return (← get)) (k := do return ())
    return (7 : Nat)) _root_.Task.Priority.default
  -- What the completion's continuation enqueues when it fires: the awaited task's resume, not the
  -- body again. Hoisted out of the `BaseIO` continuation so its type is the job's, not that monad's.
  let resume : Sched.Job := do
    record "await-completed"
    finished.set true
    return true
  -- The hooked tasks live here: a continuation whose task is dropped is not a continuation.
  let hooks ← IO.mkRef ([] : List (Task Unit))
  -- The awaited body: polled on the caller. It registers its continuation once and parks.
  let awaited : Sched.Job := do
    if (← bodyTid.get) == 0 then bodyTid.set (← IO.getTID)
    record "await-registered"
    -- `IO.asTask` reports through the task's own result, so the continuation receives the `Except`.
    let hooked ← BaseIO.bindTask completion (fun r => do
      wakerTid.set (← IO.getTID)
      match r with
      | .ok v    => value.set v
      | .error _ => pure ()
      -- Inlined rather than `q.push`, whose type is `IO`: the continuation's monad is `BaseIO`.
      -- Same discipline either way -- append and notify under the one lock.
      q.lock.atomically do
        set ((← get) ++ [resume])
        q.cv.notifyOne
      return _root_.Task.pure ())
    hooks.modify (· ++ [hooked])
    return false
  -- The sibling: polled on the caller too, and it releases the gate the completion waits on.
  let sibling : Sched.Job := do
    if (← siblingTid.get) == 0 then siblingTid.set (← IO.getTID)
    record "sibling-done"
    gate.atomically do set true; gateCv.notifyAll
    record "gate-released"
    return true
  q.push awaited
  q.push sibling
  Sched.blockOn q (do return (← finished.get))
  let order ← events.get
  let v ← value.get
  IO.println s!"exec|single|caller={callerTid}|body={← bodyTid.get}|sibling={← siblingTid.get}|waker={← wakerTid.get}|result={v}|order={String.intercalate "," order}"
  return 0

/-- **SC3 — the executor's operation records against the pure model's.**

The script is `tests/ModelOracle.lean`'s, repeated here because that oracle is a fixture outside the library
and cannot be imported; the fixture checks that both sides produce the same number of records, and it is
nine. Each outcome is *computed* from the executor's own state after the transaction, exactly as the oracle's
is computed from the model's — neither side types an expected answer, so a match is evidence about the
executor rather than agreement between two copies of a fixture.

`take` advances the pool and the scheduler together or neither, and the record says which: a task with
`taken<n>`, or `-` with `none`. -/
inductive TraceOp where
  | submit (task : Nat)
  | enqueue (task : Nat)
  | take
  | park

/-- The fixed script, position 0 to 8. -/
def traceScript : List TraceOp :=
  [.submit 0, .submit 1, .park, .take, .take, .park, .enqueue 2, .take, .take]

/-- **A carrier-side park, observed from the state while it waits.**

`Executor.park` is the operation a carrier runs, and it records the park in the shared cell and then waits
there — so the count reads one *only* while the wait is pending. Driving it in process therefore cannot
produce the record at all: the value has to be read from the state at the moment the park is in progress. So
the park is driven on a dedicated thread and the state is polled in a bounded round loop (a round count, never
a clock), which is the staging SC2's parked-first order already used for `Executor.work`.

The thread parks again whenever a park returns without the cell recording one, which is what a pending local
push does — this mode's own `submit`s leave one behind — so the park that is observed at `parked = 1` is one
whose predecessor the cell demonstrably consumed, rather than a guessed iteration. The thread is returned
rather than joined here: the work that wakes it is produced afterwards, and the caller joins it before the
mode returns. -/
private def stagePark {cap : Nat} (e : Sched.Executor Nat cap) :
    IO (_root_.Task (Except IO.Error Unit) × Option Nat) := do
  let go ← IO.mkRef true
  let w ← IO.asTask (do
    while (← go.get) do
      let _ ← e.park 0
      pure ()) _root_.Task.Priority.dedicated
  let mut parked := 0
  let mut rounds := 0
  while parked == 0 && rounds < 1000 do
    IO.sleep 1
    parked := (← e.snapshot).parked
    rounds := rounds + 1
  go.set false
  return (w, if parked == 0 then none else some parked)

/-- Join the staged carrier-side threads. Called before the mode returns whatever the readings were, so no
thread of this mode's staging outlives the invocation. -/
private def joinStaged (pending : IO.Ref (List (_root_.Task (Except IO.Error Unit)))) : IO Unit := do
  for t in (← pending.get) do
    match ← IO.wait t with
    | .ok _    => pure ()
    | .error _ => pure ()

/-- A park the state never recorded inside the round bound is a defect of this mode rather than a `parked = 0`
reading, and the two are not the same failure: the executor is stopped so every staged thread can be joined,
and the invocation fails loudly instead of printing a count the park never produced. -/
private def setupParkFailure {cap : Nat} (e : Sched.Executor Nat cap)
    (pending : IO.Ref (List (_root_.Task (Except IO.Error Unit)))) : IO Unit := do
  e.stop
  joinStaged pending
  throw (IO.userError "controls: the state never recorded the park a staged carrier-side thread was driven to")

/-- **SC3's trace:** the fixed script, one record per step, each computed from the executor's own state.

Every position is a call this thread makes — the external delivery included, on worker 0's own queue — so no
position's outcome depends on which thread wins and no carrier is started. The one exception is a **granted**
park: `Executor.park` records itself in the shared cell and waits there, so its count is read from the state
while the wait is pending, driven on its own thread (`stagePark`) and drained by the stop before that thread is
joined. The fields a reader compares are unchanged. -/
def executorTrace : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 1
  let parks ← IO.mkRef ([] : List (_root_.Task (Except IO.Error Unit)))
  let mut pos : Nat := 0
  for o in traceScript do
    match o with
    | .submit t =>
      e.submit t
      let st ← e.snapshot
      IO.println s!"exec|trace|op=submit|pos={pos}|task={t}|out=inflight{st.held}"
    | .enqueue t =>
      -- The external delivery the way this scripted trace plays it: a call this thread makes on worker 0's own
      -- queue, with the same count as a submit. It is deliberately **not** the shared route: the shared route
      -- wakes a parked worker, and a park is pending at position 5, so the woken thread and this thread would
      -- race for the one item — the trace's outcome would then depend on which thread won.
      e.submit t
      let st ← e.snapshot
      IO.println s!"exec|trace|op=enqueue|pos={pos}|task={t}|out=inflight{st.held}"
    | .take =>
      let got ← e.take
      let st ← e.snapshot
      match got with
      | some x => IO.println s!"exec|trace|op=take|pos={pos}|task={x}|out=taken{st.taken}"
      | none   => IO.println s!"exec|trace|op=take|pos={pos}|task=-|out=none"
    | .park =>
      if (← e.snapshot).held ≠ 0 then
        -- Work is held, so the park is refused and answered at once rather than waited on.
        let _ ← e.park 0
        IO.println s!"exec|trace|op=park|pos={pos}|task=-|out=none"
      else
        -- Nothing is held, so the park is granted: `Executor.park` records itself in the shared cell and
        -- waits there, so it is driven on its own thread and the count is read from the state while the
        -- wait is pending — a value this thread observed, not one it assumed.
        let (w, seen) ← stagePark e
        parks.modify (· ++ [w])
        match seen with
        | some parked => IO.println s!"exec|trace|op=park|pos={pos}|task=-|out=parked{parked}"
        | none        => setupParkFailure e parks
    pos := pos + 1
  -- The park at position 5 recorded itself and waits; the delivery is a call this thread made on the local
  -- route and owes it no wake, so the wait is ended by the stop and the staging thread is then joined. No
  -- carrier is started by this mode.
  e.stop
  joinStaged parks
  return 0

/-- **SC2 — an injected completion wakes a waiting carrier, and shutdown delivers the staged work once.**

Two event orders, and neither is decided by elapsed time. In the *notification-first* order the producer
submits before any carrier exists, so a carrier started afterwards finds the work rather than parking. In the
*parked-first* order the carrier is started first, the harness waits until the state *says* it is parked, and
only then does the producer act — which is the order a naive protocol hangs on, since a notification with no
waiter is lost.

Then the shutdown half: two identities staged at the public `submit`, shutdown, and a carrier-side thread
that takes until the executor is stopping with nothing left. `delivered` is what it actually took, so a drain
that reported a zero count while completing nothing could not pass as one that delivered both.

`before` and `after` are the pending work completing in each order; each must be exactly one. The events are
appended where they happen, in the order they happened, and nothing retypes them from a desired result. -/
def executorPark (cap : Nat) : IO UInt32 := do
  let events ← IO.mkRef ([] : List String)
  let record (e : String) : IO Unit := events.modify (· ++ [e])

  -- Order 1: notification before any carrier parks.
  let e1 ← Sched.Executor.new Nat cap 1
  e1.submit 7
  record "pre-notify=emitted-before-park"
  let got1 ← IO.mkRef false
  let w1 ← IO.asTask (do
    match ← e1.work with
    | some _ => got1.set true
    | none   => pure ()) _root_.Task.Priority.dedicated
  match ← IO.wait w1 with
  | .ok _    => if ← got1.get then record "pre-notify=completed"
  | .error e => IO.println s!"executor-park: order 1 errored: {e}"

  -- Order 2: the carrier parked first, confirmed from the state before the producer acts.
  let e2 ← Sched.Executor.new Nat cap 1
  let got2 ← IO.mkRef false
  -- The carrier starts *first*: `Executor.park` is the carrier-side operation, and it records the park in
  -- the shared cell and waits there, so the state is read while the wait is pending — and the producer acts
  -- only once the state says the park has happened, which is what makes this the order a naive protocol
  -- hangs on: a notification with no waiter is lost.
  let (w2, parked2) ← stagePark e2
  match parked2 with
  | some _ => record "parked-first=parked"
  | none   => setupParkFailure e2 (← IO.mkRef [w2])
  -- A producer that is not the parked carrier takes the **shared** route: a local push into a worker's own
  -- queue is the owner's alone (the owner is running the step that makes it), so the foreign producer here is
  -- the shape the shared inject exists for. The assertion is unchanged — a notification with no waiter is lost.
  -- A refused push would leave the staged park waiting for a notification this scenario asserts, so it is a
  -- setup failure, retired through the stop and the staged join rather than counted as a success.
  match ← e2.pushInjectRaw 7 with
  | .accepted => record "producer=emitted-after-park"
  | .refused  => setupParkFailure e2 (← IO.mkRef [w2])
  match ← IO.wait w2 with
  | .ok _    => got2.set true; record "parked-first=completed"
  | .error e => IO.println s!"executor-park: order 2 errored: {e}"

  -- Shutdown: stage two identities, stop, and let a carrier drain them. The drain takes through the same
  -- operation a carrier takes with and ends when the executor is stopping with nothing left, so it neither
  -- waits on a notification that a stop would not deliver nor reads a clock.
  let e3 ← Sched.Executor.new Nat cap 1
  let seen ← IO.mkRef ([] : List Nat)
  let carrier ← IO.asTask (do
    let mut go := true
    while go do
      match ← e3.takeFor 0 with
      | some x => seen.modify (· ++ [x])
      | none   => if ← e3.isStopping then go := false else IO.sleep 1) _root_.Task.Priority.dedicated
  let queued : List Nat := [31, 32]
  for t in queued do e3.submit t
  e3.stop
  match ← IO.wait carrier with
  | .error e => IO.println s!"executor-park: the carrier errored: {e}"
  | .ok _    => pure ()
  let delivered ← seen.get
  let st ← e3.snapshot
  if delivered.isEmpty then record "drain=1" else record "drain=0"

  let before := if ← got1.get then 1 else 0
  let after := if ← got2.get then 1 else 0
  IO.println s!"exec|park|before={before}|after={after}|observed={String.intercalate "," (← events.get)}|queued=[{String.intercalate "," (queued.map toString)}]|delivered=[{String.intercalate "," (delivered.map toString)}]|remaining={st.held}"
  return 0

/-- The value of a `--key=value` argument, for the modes that take one. -/
def argValue (args : List String) (key : String) : Option String :=
  args.findSome? fun a =>
    if a.startsWith (key ++ "=") then some ((a.drop (key.length + 1)).toString) else none

/-- The value of a space-separated `--key value` argument, the form a mode driven by a shell fixture
takes. -/
def argAfter : List String → String → Option String
  | k :: v :: rest, key => if k == key then some v else argAfter (v :: rest) key
  | _, _ => none

/-- A numeric argument, in either spelling a mode accepts (`--key=4` and `--key 4`), or the default. -/
def argNat (args : List String) (key : String) (default : Nat) : Nat :=
  match argValue args key with
  | some v => (String.toNat? v).getD default
  | none   => ((argAfter args key).bind String.toNat?).getD default


/-- The best of `k` runs of `x`, in microseconds. Best rather than mean: the thing being measured is the
runtime's own cost, and a mean would mostly report what the rest of the machine was doing. -/
def bestMicros (k : Nat) (x : IO Unit) : IO Nat := do
  let mut best := 0
  for _ in List.range k do
    let t0 ← IO.monoNanosNow
    x
    let t1 ← IO.monoNanosNow
    if best == 0 || t1 - t0 < best then best := t1 - t0
  return best / 1000

/-- **The runtime against the stock pool, on the two shapes the plan measures.**

`spike` measures Lean's scheduler; this measures ours on the same work. The work unit is the same on both
sides — one `Std.Mutex`-guarded increment — so the difference is the scheduler and not the payload.

The second shape is the one the plan's M4 exists for: four tasks that each sleep. Both sides overlap them now —
the stock pool on its eight workers, and this runtime by routing each sleep through the blocking pool
(`Runtime.spawnBlocking`), off the single carrier. Before the pool existed the `leanin` half serialised on the
carrier and read ≈4× the stock row; the number printed now is the pool's, and the row is its own record that the
defect is gone.

Not part of the library: a diagnostic, run as `lake exe controls --runtime-bench`. -/
def runtimeBench : IO UInt32 := do
  let n := 10000
  let blockers := 4
  let d : UInt32 := 25
  let k := 5
  IO.println s!"runtime bench: {n} tasks, {blockers} x {d}ms sleep, best of {k}"

  -- Shape 1: `n` independent units of work, each taking the same mutex once, spawned and then joined. The
  -- baseline is Lean's native `Task` at default priority -- a C++ task object pushed to the runtime's worker
  -- pool and joined with `lean_io_wait` -- which is the fastest unit of scheduled work Lean has, and not the
  -- same programming model as `Std.Async` or this runtime: its body runs to completion, it cannot yield.
  let stockTiny ← bestMicros k do
    let m ← Std.Mutex.new (0 : Nat)
    let ts ← (List.range n).mapM (fun _ =>
      IO.asTask (m.atomically do set ((← get) + 1)) _root_.Task.Priority.default)
    for t in ts do let _ ← IO.wait t
    pure ()
  let oursTiny ← bestMicros k do
    let m ← Std.Mutex.new (0 : Nat)
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO (m.atomically do set ((← get) + 1))
    let _ ← Runtime.run e (do
      let hs ← (List.range n).mapM (fun _ => LeanIn.Task.Async.spawn body)
      for h in hs do let _ ← LeanIn.Task.Async.await h
      pure ())
    pure ()
  IO.println s!"{n} tasks, spawn+join   : native Task (default prio) {stockTiny}us / leanin {oursTiny}us"
  -- The native *green* baseline: `Async.block` drives Lean's async runtime on this thread, and `async`/`await`
  -- are its task, so this is the closest analogue of the runtime above rather than of the pool.
  let stockGreen ← bestMicros k do
    let m ← Std.Mutex.new (0 : Nat)
    Std.Async.Async.block do
      let hs ← (List.range n).mapM (fun _ =>
        Std.Async.async (m.atomically do set ((← get) + 1)))
      for h in hs do let _ ← Std.Async.await h
      pure ()
  IO.println s!"{n} tasks, spawn+join   : Std.Async {stockGreen}us"


  -- Shape 2: blocking work. Each task sleeps, which on one carrier stops everything.
  let stockSleep ← bestMicros k do
    let ts ← (List.range blockers).mapM (fun _ =>
      IO.asTask (IO.sleep d) _root_.Task.Priority.default)
    for t in ts do let _ ← IO.wait t
    pure ()
  let oursSleep ← bestMicros k do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let pool ← Runtime.BlockingPool.new blockers
    let _ ← Runtime.run e (do
      let hs ← (List.range blockers).mapM (fun _ =>
        LeanIn.Task.Async.spawn (Runtime.spawnBlocking pool hooks (IO.sleep d)))
      for h in hs do let _ ← LeanIn.Task.Async.await h
      pure ())
    Runtime.BlockingPool.shutdownAndWait pool
    pure ()
  IO.println s!"{blockers} x {d}ms sleeps      : stock {stockSleep}us / leanin {oursSleep}us"

  -- Where our code actually ran, which is the other half of any throughput number.
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let tids ← IO.mkRef ([] : List UInt64)
  let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
    tids.modify (· ++ [← IO.getTID])
  let _ ← Runtime.run e (do
    let hs ← (List.range 64).mapM (fun _ => LeanIn.Task.Async.spawn body)
    for h in hs do let _ ← LeanIn.Task.Async.await h
    pure ())
  let distinct := (← tids.get).foldl (fun acc t => if acc.contains t then acc else acc ++ [t]) []
  IO.println s!"64 spawned tasks       : {distinct.length} distinct threads"
  return 0

/-- **Where a work item can be delayed, and by how much.** Three shapes, each measured rather than argued:

* `tail` — the same O(1) payload on both sides, so the number is the *scheduler's* and not the payload's: how
  long after the first task does the last of them start.
* `queue` — `W` workers occupied by blocking work, then `W` more tasks that want a worker. This is the pool's
  starvation shape: with no spare worker, ready work does not run at all, for as long as the occupiers hold on.
* `blockqueue` — the same workload with the blockers routed through this runtime's blocking pool: `W` pool jobs
  of 300ms and `W` further items queued behind them, at a pool width printed on the line. At `W` workers the
  further items finish about a blocker later; the same line at one worker is the control that it reads the
  pool's width rather than a fixed quantity.
* `dedicated` — one OS thread per task, which is what "more threads than workers" means when the priority asks
  for it. `LEAN_NUM_THREADS` does not affect this one.

Diagnostic, not part of the library: `lake exe controls --runtime-tail`. -/
def runtimeTail : IO UInt32 := do
  let n := 10000
  -- (1) How far behind can a work item get? Every task records when it *started*; the last start is the tail.
  let m ← Std.Mutex.new (0 : Nat)
  let t0 ← IO.monoNanosNow
  let ts ← (List.range n).mapM (fun _ => IO.asTask (do
    let t ← IO.monoNanosNow
    m.atomically do set (max (← get) (t - t0))) _root_.Task.Priority.default)
  for t in ts do let _ ← IO.wait t
  let poolLast ← m.atomically get
  IO.println s!"tail    : pool, last of {n} tasks started {poolLast / 1000}us after the first"

  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let m2 ← Std.Mutex.new (0 : Nat)
  let t1 ← IO.monoNanosNow
  let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
    let t ← IO.monoNanosNow
    m2.atomically do set (max (← get) (t - t1))
  let _ ← Runtime.run e (do
    let hs ← (List.range n).mapM (fun _ => LeanIn.Task.Async.spawn body)
    for h in hs do let _ ← LeanIn.Task.Async.await h
    pure ())
  let t2 ← IO.monoNanosNow
  let oursLast ← m2.atomically get
  IO.println s!"tail    : leanin, last of {n} tasks started {oursLast / 1000}us after the first, run {(t2 - t1) / 1000}us"

  -- (2) Queued behind blocking work: W workers occupied for 300ms, then W more tasks want a worker.
  let w : Nat := 8
  let t3 ← IO.monoNanosNow
  let blockers ← (List.range w).mapM (fun _ => IO.asTask (IO.sleep 300) _root_.Task.Priority.default)
  IO.sleep 100
  let after ← (List.range w).mapM (fun _ => IO.asTask (return ()) _root_.Task.Priority.default)
  for t in after do let _ ← IO.wait t
  let t4 ← IO.monoNanosNow
  IO.println s!"queue   : {w} workers blocked 300ms; {w} further tasks finished at {(t4 - t3) / 1000}us"
  for t in blockers do let _ ← IO.wait t

  -- (2b) The same 8 × 300ms workload with the blockers in the runtime's blocking pool. `w` jobs occupy the
  -- pool's workers and `w` further items queue behind them; the pool's width is the line's own configuration,
  -- so the reading is compared against the width printed beside it and not across a `LEAN_NUM_THREADS` setting.
  -- At `w` workers the further items finish about a blocker later; at one worker the blockers serialise again,
  -- which is the control that the line measures the pool's width rather than a fixed quantity.
  let blockQueue (width : Nat) : IO Unit := do
    let hooks ← Runtime.Hooks.new
    let be ← Sched.Executor.new LeanIn.Task.Item 256 1
    let pool ← Runtime.BlockingPool.new width
    let b0 ← IO.monoNanosNow
    let _ ← Runtime.run be (do
      let bjobs ← (List.range w).mapM (fun _ =>
        LeanIn.Task.Async.spawn (Runtime.spawnBlocking pool hooks (IO.sleep 300)))
      let bmore ← (List.range w).mapM (fun _ =>
        LeanIn.Task.Async.spawn (Runtime.spawnBlocking pool hooks (pure () : IO Unit)))
      for h in bmore do let _ ← LeanIn.Task.Async.await h
      for h in bjobs do let _ ← LeanIn.Task.Async.await h
      pure ())
    let b1 ← IO.monoNanosNow
    Runtime.BlockingPool.shutdownAndWait pool
    IO.println s!"blockqueue : {w} pool jobs of 300ms on {width} workers; last finished at {(b1 - b0) / 1000}us"
  blockQueue w
  blockQueue 1

  -- (3) Ten thousand dedicated tasks: one OS thread each.
  let t5 ← IO.monoNanosNow
  let many ← (List.range 10000).mapM (fun _ => IO.asTask (return ()) _root_.Task.Priority.dedicated)
  for t in many do let _ ← IO.wait t
  let t6 ← IO.monoNanosNow
  IO.println s!"dedicat : 10000 dedicated tasks, one thread each, ran in {(t6 - t5) / 1000}us"
  return 0

/-- **Shared mutable state, and what each design has to pay for it.**

Three measurements, because the interesting question is not "who is faster" but "what does the *same* shared
state cost under each discipline":

* Each side runs the same counter with the strongest discipline its design *requires*: the pool's tasks run on
  eight threads, so it must hold a mutex; this runtime has one carrier, so a plain `IO.Ref` is already correct
  and it pays nothing. The final count is printed on both sides, so a lost update would be visible rather than
  assumed away — and a third measurement shows why the pool cannot drop its lock: a wider window (fewer tasks,
  more increments each) loses updates without it.
Not measured here, and deliberately: a task that holds a blocking lock across a yield wedges the carrier, so
demonstrating it means hanging a process. It is structural rather than empirical — the second task's `lock`
cannot return, because the only thread that could release it is inside that call — and it belongs in a
scenario with a watchdog, not in a diagnostic.

Diagnostic: `lake exe controls --runtime-shared`. -/
def runtimeShared : IO UInt32 := do
  let n := 10000
  -- The pool, with the lock its eight threads require.
  let t0 ← IO.monoNanosNow
  let m ← Std.Mutex.new (0 : Nat)
  let ts ← (List.range n).mapM (fun _ => IO.asTask (m.atomically do set ((← get) + 1)) _root_.Task.Priority.default)
  for t in ts do let _ ← IO.wait t
  let poolCount ← m.atomically get
  let t1 ← IO.monoNanosNow
  -- This runtime, with nothing but a ref: one carrier, so there is nothing to guard against.
  let r ← IO.mkRef (0 : Nat)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do r.set ((← r.get) + 1)
  let t2 ← IO.monoNanosNow
  let _ ← Runtime.run e (do
    let hs ← (List.range n).mapM (fun _ => LeanIn.Task.Async.spawn body)
    for h in hs do let _ ← LeanIn.Task.Async.await h
    pure ())
  let oursCount ← r.get
  let t3 ← IO.monoNanosNow
  IO.println s!"shared  : pool+mutex {(t1 - t0) / 1000}us count={poolCount} / leanin+ref {(t3 - t2) / 1000}us count={oursCount}"
  -- …and the control for the pool's lock: same shape, wider window, no lock.
  let wide := 200000
  let raw ← IO.mkRef (0 : Nat)
  let ts2 ← (List.range 4).mapM (fun _ => IO.asTask (do
    for _ in List.range wide do
      raw.set ((← raw.get) + 1)) _root_.Task.Priority.default)
  for t in ts2 do let _ ← IO.wait t
  let rawCount ← raw.get
  IO.println s!"shared  : pool WITHOUT its lock: {rawCount} of {4 * wide} (lost {4 * wide - rawCount}) — so the lock is not optional there"

  return 0

/-- Spawn a child and await it, `n` times, inside one driver run: the round-trip shape, with the driver's
setup outside the measurement. -/
def roundTripProgram (ticks : IO.Ref Nat) (n : Nat) : LeanIn.Task.Async Unit := do
  let rec go (m : Nat) : LeanIn.Task.Async Unit := do
    if m = 0 then pure ()
    else
      let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.ofIO do ticks.modify (· + 1))
      let _ ← LeanIn.Task.Async.await h
      go (m - 1)
  go n

/-- The round-trip figure: one child spawned and awaited immediately, repeated, inside one driver run. The
`spawn+take` row above is the queue's throughput; this is what a dependent chain costs per link. -/
def roundTripMicros (k : Nat) : IO Nat := do
  let ticks ← IO.mkRef (0 : Nat)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let t0 ← IO.monoNanosNow
  let _ ← Runtime.run e (roundTripProgram ticks k)
  let t1 ← IO.monoNanosNow
  return (t1 - t0) / k

/-- **What one operation costs.** The end-to-end benchmarks say we are slower; these say which operation is
paying for it, in nanoseconds, best of three.

Each row is one call, so a task's cost is the sum of the rows it uses: a spawn-and-join task takes one submit
or spawn, one `work` per step, usually an `await` (an acquire load when the cell is already resolved, one
waiter-lock critical section when it has to register) and a `resume`. The comparison rows are the primitives
Tokio-style designs do *not* pay: a mutex critical section, a condvar notification with nobody parked, and a
`Join` (whose own `Std.Mutex` is built with it).

The last row is the blocking pool's cost from the carrier, decomposed the way the cancellation rows are: the
submission alone and a spawn-and-await round trip through the runtime, each over `k` trivial jobs at a pool
width printed on the line, because the figure means nothing without the configuration it was taken at.

Diagnostic: `lake exe controls --runtime-ops`. -/
def runtimeOps : IO UInt32 := do
  let k := 20000
  let best (x : IO Unit) : IO Nat := do
    let mut b := 0
    for _ in List.range 2 do
      let t0 ← IO.monoNanosNow
      x
      let t1 ← IO.monoNanosNow
      if b == 0 || t1 - t0 < b then b := t1 - t0
    return b / k        -- b is nanoseconds, so this is ns per operation
  let r ← IO.mkRef (0 : Nat)
  let refNs ← best do for _ in List.range k do r.set ((← r.get) + 1)
  let m ← Std.Mutex.new (0 : Nat)
  let mutexNs ← best do for _ in List.range k do m.atomically do set ((← get) + 1)
  let cv ← Std.Condvar.new
  let notifyNs ← best do for _ in List.range k do cv.notifyOne
  let joinNs ← best do for _ in List.range k do let _ ← LeanIn.Task.Join.new (α := Unit)
  -- What the "pool" baseline in the benchmark measures, one unit of it: a native `Task` with a trivial body,
  -- spawned at default priority and joined.
  let nativeNs ← best do for _ in List.range k do
    let t ← IO.asTask (pure ()) _root_.Task.Priority.default
    let _ ← IO.wait t
  -- The same round trip for this runtime: the latency figure, whose counterpart is the native row above.
  let roundNs ← roundTripMicros k
  -- The overflow path in isolation: `Ring.keepFirst` then `push` on a full ring, which is what the overflow
  -- does once per ~128 enqueues. The kept half's slots are neither read nor rewritten — the live count moves —
  -- so this is the cost of one overflow event.
  let mut full : LeanIn.Ring Nat 256 := LeanIn.emptyRing Nat 256
  for i in List.range 256 do full := full.push i
  let overflowNs ← best do for _ in List.range k do
    let r := (full.keepFirst (256 / 2)).push 0
    if r.size ≠ 256 / 2 + 1 then IO.println "overflow kept the wrong count"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (pure ())
  let spawnNs ← best do for _ in List.range k do e.spawn item
  let e2 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let submitNs ← best do for _ in List.range k do e2.submit item
  let e3 ← Sched.Executor.new LeanIn.Task.Item 256 1
  for _ in List.range k do e3.submit item
  let workNs ← best do for _ in List.range k do let _ ← e3.takeFor 0
  -- The steady state the benchmarks run in: enqueue a step and consume it, so the ring never saturates.
  -- The rows above measure a *burst* -- 20 000 items through a 256-slot ring -- which is a different cost.
  let e4 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let steadyNs ← best do for _ in List.range k do
    e4.spawn item
    let _ ← e4.takeFor 0
  -- The blocking pool's cost from the carrier, decomposed the way the cancellation rows are. `submit` is the
  -- submission *alone*, with the queue kept short by awaiting each job before the next submit — a tight submit
  -- loop would starve the workers and measure the queue's growing `List` append rather than the call. The
  -- round trip is the same job spawned and awaited through the runtime, which is what the carrier actually
  -- pays. The configuration is on the printed line, so the row cannot be read without the job count and pool
  -- width it was taken at. Best of two, like the rows beside it.
  let pw := 4
  let poolBench : IO (Nat × Nat) := do
    let p ← Runtime.BlockingPool.new pw
    let mut subNs := 0
    for _ in List.range k do
      let pr ← IO.Promise.new (α := Unit)
      let s0 ← IO.monoNanosNow
      Runtime.BlockingPool.submit p (pr.resolve ())
      let s1 ← IO.monoNanosNow
      subNs := subNs + (s1 - s0)
      let _ ← IO.wait (pr.result?.map (fun _ => ()) (sync := true))
    Runtime.BlockingPool.shutdownAndWait p
    let hooks ← Runtime.Hooks.new
    let pe ← Sched.Executor.new LeanIn.Task.Item 256 1
    let p2 ← Runtime.BlockingPool.new pw
    let rt0 ← IO.monoNanosNow
    let _ ← Runtime.run pe (do
      for _ in List.range k do
        let h ← LeanIn.Task.Async.spawn (Runtime.spawnBlocking p2 hooks (pure () : IO Unit))
        let _ ← LeanIn.Task.Async.await h
        pure ())
    let rt1 ← IO.monoNanosNow
    Runtime.BlockingPool.shutdownAndWait p2
    return (subNs / k, (rt1 - rt0) / k)
  let mut subPer := 0
  let mut rtPer := 0
  for _ in List.range 2 do
    let (s, r) ← poolBench
    if subPer == 0 || s < subPer then subPer := s
    if rtPer == 0 || r < rtPer then rtPer := r
  IO.println s!"ops: native Task spawn+join {nativeNs}ns | ref set/get {refNs}ns | mutex section {mutexNs}ns | notify (nobody parked) {notifyNs}ns"
  IO.println s!"ops: leanin Ring.keepFirst+push (full 256) {overflowNs}ns | leanin spawn+await round trip {roundNs}ns"
  IO.println s!"ops: Join.new {joinNs}ns | Executor.spawn {spawnNs}ns | Executor.submit {submitNs}ns | Executor.takeFor {workNs}ns | spawn+take (steady) {steadyNs}ns"
  IO.println s!"ops: blocking pool, {k} jobs on {pw} workers: submit {subPer}ns | spawn+await round trip {rtPer}ns per job ({rtPer / 1000}us)"
  return 0

/-- **The workload the `Std.Async` row is compared on, swept.** 10 000 units, each taking one mutex and
incrementing a counter, spawned and then joined -- the shape `--runtime-bench` measures against
`Std.Async.Async.block`.

Ours takes its worker count as an argument, so the row sweeps in-process. The stock pool's size is fixed when
the process starts, so its row sweeps by re-running the executable under `LEAN_NUM_THREADS`. The row with no
body separates the pool and the task machinery from the mutex the body takes.

Diagnostic: `lake exe controls --runtime-async`, and `LEAN_NUM_THREADS=n lake exe controls --runtime-async`. -/
def runtimeAsync : IO UInt32 := do
  let n := 10000
  let k := 5
  let ours (workers : Nat) (body : LeanIn.Task.Async Unit) : IO Nat := bestMicros k do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 workers
    let _ ← Runtime.run e (do
      let hs ← (List.range n).mapM (fun _ => LeanIn.Task.Async.spawn body)
      for h in hs do let _ ← LeanIn.Task.Async.await h
      pure ())
    pure ()
  let m ← Std.Mutex.new (0 : Nat)
  let counting : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO (m.atomically do set ((← get) + 1))
  for w in [1, 2, 4, 8] do
    let t ← ours w counting
    IO.println s!"async shape  {n} tasks  leanin {w} workers      : {t}us"
  let nop : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO (pure ())
  for w in [1, 4] do
    let t ← ours w nop
    IO.println s!"async shape  {n} tasks  leanin {w} workers, no body: {t}us"
  let green ← bestMicros k do
    let m ← Std.Mutex.new (0 : Nat)
    Std.Async.Async.block do
      let hs ← (List.range n).mapM (fun _ => Std.Async.async (m.atomically do set ((← get) + 1)))
      for h in hs do let _ ← Std.Async.await h
      pure ()
  IO.println s!"async shape  {n} tasks  Std.Async                 : {green}us"
  return 0

/-- **Where one executor transaction's nanoseconds go.** A transaction is the lock, a copy of the state and
the scheduler; the pool's part of it is a ring mutation, and a ring mutation copies its array whenever the
array is still referenced somewhere else -- which is exactly what reading the state out of the mutex cell
leaves behind. Two ring rows settle that: `push` with the array uniquely held (the old ring is dead at the
call) against `push` with a live ring sharing it.

The `+ Pool.submit` row is the pool's own mutation now: the inject left `Pool` for the executor's shared cell,
so the append a burst walks is no longer inside this transaction, and the shared list's own cost is what the
`--runtime-carriers` rows are about.

Diagnostic: `lake exe controls --runtime-unit`. -/
def runtimeUnit : IO UInt32 := do
  let k := 20000
  let best (x : IO Unit) : IO Nat := do
    let mut b := 0
    for _ in List.range 2 do
      let t0 ← IO.monoNanosNow
      x
      let t1 ← IO.monoNanosNow
      if b == 0 || t1 - t0 < b then b := t1 - t0
    return b / k
  let item : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (pure ())
  -- The transaction's own state: a worker's pool and the wake protocol beside it — the pair the executor's
  -- `State` used to name, written out here because that structure is gone and this row is about the cost of
  -- the transaction, not about the executor. `Pool.submit`/`spawn` return the overflow they did not keep, so
  -- the row takes the pool half of each result.
  let init : LeanIn.Sched.Pool LeanIn.Task.Item 256 × LeanIn.Sched.Scheduler :=
    (LeanIn.Sched.emptyPool LeanIn.Task.Item 256, LeanIn.Sched.Scheduler.initial 1)
  let m ← Std.Mutex.new init
  let plumb ← best do for _ in List.range k do
    m.atomically do let s ← get; set (s.1, s.2.enqueue)
  let withsub ← best do for _ in List.range k do
    m.atomically do
      let s ← get
      set ((s.1.submit item).2, s.2.enqueue)
  let withspawn ← best do for _ in List.range k do
    m.atomically do
      let s ← get
      set ((s.1.spawn item).2, s.2.enqueue)
  let uni ← best do
    let mut r : LeanIn.Ring Nat 256 := LeanIn.emptyRing Nat 256
    for i in List.range k do r := r.push i
    if r.size = 0 then IO.println "push did nothing"
  let sh ← best do
    let base : LeanIn.Ring Nat 256 := LeanIn.emptyRing Nat 256
    for i in List.range k do
      let r := base.push i
      if r.size = 0 then IO.println "push did nothing"
  IO.println s!"unit: transaction plumbing {plumb}ns | + Pool.submit {withsub}ns | + Pool.spawn {withspawn}ns"
  IO.println s!"unit: Ring.push unique array {uni}ns | array shared with a live ring {sh}ns"
  return 0

/-- Distinct elements, in order. The detector the thread-identity observations are read with, named so that its
own control below can call the same function rather than a lookalike. -/
private def distinctOf (xs : List UInt64) : List UInt64 :=
  xs.foldl (fun acc t => if acc.contains t then acc else acc ++ [t]) []

/-- The bytes a client read back, as one record field: `\`→`\\`, CR→`\r`, LF→`\n`, every other byte verbatim.
Named so the scenario's own literal can be written in exactly the escaping this prints. -/
private def escBytes (b : ByteArray) : String :=
  String.ofList <| b.toList.flatMap (fun c =>
    if c == 0x5C then ['\\', '\\']
    else if c == 0x0D then ['\\', 'r']
    else if c == 0x0A then ['\\', 'n']
    else [Char.ofNat c.toNat])

/-- **Echo an accepted connection until the peer stops, then shut it down.** This is `runtimeNet`'s accept-loop
body: it runs on a connection an accept loop produced, and its socket operations are the runtime's own path
rather than `Std.Async`'s. A socket failure ends the connection rather than the mode, which is what the body of
an accept loop wants: the peer going away mid-stream is an ordinary event here.

`partial` because a connection has no bound, and `Async` is `Inhabited`. -/
private partial def echoAccepted (hooks : Runtime.Hooks) (c : Runtime.Conn) :
    LeanIn.Task.EAsync IO.Error Unit := do
  try
    match ← Runtime.Conn.recv c hooks with
    | none    => Runtime.Conn.shutdown c hooks
    | some bs => Runtime.Conn.send c hooks bs; echoAccepted hooks c
  catch _ => pure ()

/-- **W2's evidence: sockets driven from our carriers.**

The server half is ours — bind, an accept loop of ours, one task per connection, all as `Task.Async` steps on
one executor driven by one thread. The client half is deliberately `Std.Async`'s, driven by `Async.block` on
this thread: a client that is not ours is what makes the thread identities mean anything.

One record line, in the shape the scenario fixtures read, and controls for the detectors in it, because an
absence detector that cannot report a presence proves nothing. The thread detector is shown counting two on a
two-distinct sample and one on a repeat. The reply comparison is shown against a payload with one extra byte,
where it must find nothing. And `heldBefore` is the same observer as `inFlightAfter`, read while three items
are deliberately queued and nothing is driving — `3` and then `0` is a reader that moves, where a first
attempt at this control read the pool from inside a running connection body and got `0`, which proves nothing:
a carrier drains the pool as it goes, so that reading is legitimately empty.

Diagnostic: `lake exe controls --runtime-net`. -/
def runtimeNet : IO UInt32 := do
  let n := 16
  let payload : ByteArray := "leanin over a socket".toUTF8
  let hooks ← Runtime.Hooks.new
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let addr ← Runtime.Listener.sockName l
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let srvTids ← IO.mkRef ([] : List UInt64)
  let body : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit := fun c => do
    let tid ← monadLift (IO.getTID : IO UInt64)
    srvTids.modify (· ++ [tid])
    echoAccepted hooks c
  -- the control: the pool holds work only until a carrier takes it, so the reader is shown a queue nothing is
  -- draining. These three no-op items are taken first when the driver starts, and they change nothing else.
  for _ in List.range 3 do e.submit (LeanIn.Task.Item.ofAction (pure ()))
  let (heldBefore, _) ← e.observe
  let server ← IO.asTask (Runtime.run e (do
    srvTids.modify (· ++ [← IO.getTID])
    Runtime.serveNJoin hooks l n body)) _root_.Task.Priority.dedicated
  let clientTid ← IO.getTID
  let t0 ← IO.monoNanosNow
  let replies ← Std.Async.Async.block do
    let hs ← (List.range n).mapM (fun _ => Std.Async.async (do
      let c ← Std.Async.TCP.Socket.Client.mk
      c.connect addr
      c.send payload
      let got ← c.recv? 65536
      c.shutdown
      return got))
    hs.mapM (fun h => Std.Async.await h)
  let t1 ← IO.monoNanosNow
  let outcome ← IO.wait server
  let tids ← srvTids.get
  let distinct := distinctOf tids
  let exact := (replies.filter (fun r => r == some payload)).length
  let perturbed := (replies.filter (fun r => r == some (payload.push 0))).length
  -- An error-channel probe lived here: a refused connect to a dead port, and an accepted connect to this run's
  -- own listener as its affirmative control. It was removed rather than fixed in place because it makes the
  -- process die with SIGSEGV, and two things about it are worth keeping:
  --
  -- * A socket's descriptor closes when the Lean object owning it is collected. The first version read the
  --   listener's address early and probed later, and was refused by a socket it had just served sixteen
  --   connections on; reading the address in the same step as the probe fixed that, which is why the second
  --   version reached the accepted connect at all.
  -- * With the listener kept alive across the probe, the process then segfaults — during the run, not at the
  --   exit, and before the record is printed. The likely shape is a libuv handle finalised at a point the loop
  --   is no longer prepared for, but that is a hypothesis and not a finding: it needs isolating in its own mode
  --   before anything is built on it.
  --
  -- What is *not* in doubt is the library: `EAsync` is in and the socket layer returns failures rather than
  -- raising. `Runtime.Io.connect` is the connect a client uses; `--runtime-connect` exercises its failure channel.
  let (inFlightAfter, _) ← e.observe
  -- A shipped-path echo server for the same workload was tried here and backed out: an accept loop with a
  -- per-connection `background` does not elaborate inside this module (`whnf` heartbeat exhaustion in the
  -- shipped combinators). The comparison it was for is W16's item, where the server under the harness is a
  -- variable by design rather than a second copy of the loop living in a diagnostic.
  match outcome with
  | .error err => IO.println s!"net|failed={err}"; return 1
  | .ok (.error err) => IO.println s!"net|failed={err}"; return 1
  | .ok (.ok ()) =>
    IO.println s!"net|connections={n}|serverThreads={distinct.length}|clientAmongServer={distinct.contains clientTid}|echoes={exact}|heldBefore={heldBefore}|inFlightAfter={inFlightAfter}|wallUs={(t1 - t0) / 1000}"
    IO.println s!"netctl|threadsOnTwo={(distinctOf [0, 1]).length}|threadsOnRepeat={(distinctOf [7, 7]).length}|perturbed={perturbed}"
    return 0

/-- The route a listener bound with, as the group contract's own token. -/
private def routeText : Runtime.ListenerRoute → String
  | .exclusive => "exclusive"
  | .reuseport => "reuseport"
  | .handoff   => "handoff"

/-- Run one `IO` action on a pinned connection's carrier and return its result. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e => pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- The per-connection record: the payload the peer sent, the thread that ran the handler step, the shim's
pump thread, and (on the group route) the loop that accepted the connection. -/
private def rawConnectionRecord (payload : ByteArray) (perLoop : Bool)
    (acceptedLoop? : Option Nat) : IO Unit := do
  let tid ← (IO.getTID : IO UInt64)
  let pump := (← Runtime.Io.pumpTid?).map toString |>.getD "none"
  let loopField :=
    if perLoop then
      match acceptedLoop? with
      | some id => s!" acceptedLoop={id}"
      | none    => " acceptedLoop=none"
    else ""
  IO.println s!"  {escBytes payload} -> echo, on carrier {tid}, pump {pump}{loopField}"

/-- Read a shared connection to end of stream, keeping every byte. -/
private partial def readConnAll (hooks : Runtime.Hooks) (c : Runtime.Conn) (acc : ByteArray) :
    LeanIn.Task.EAsync IO.Error ByteArray := do
  match ← Runtime.Conn.recv c hooks with
  | none    => return acc
  | some bs => readConnAll hooks c (acc ++ bs)

/-- Answer one shared connection with the bytes it sent, then close it. -/
private def rawEchoConn (hooks : Runtime.Hooks) (perLoop : Bool)
    (c : Runtime.Conn) : LeanIn.Task.EAsync IO.Error Unit := do
  let payload ← readConnAll hooks c ByteArray.empty
  monadLift (rawConnectionRecord payload perLoop none)
  Runtime.Conn.send c hooks payload
  Runtime.Conn.shutdown c hooks

/-- Read a pinned connection to end of stream, keeping every byte. -/
private partial def readPinnedAll (pc : Runtime.PinnedConn) (acc : ByteArray) :
    Runtime.Pinned ByteArray := do
  match ← Runtime.PinnedConn.recv pc 65536 with
  | none    => return acc
  | some bs => readPinnedAll pc (acc ++ bs)

/-- Answer one pinned connection with the bytes it sent. -/
private def rawEchoPinned (perLoop : Bool) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let acceptedLoop? ← Runtime.PinnedConn.acceptedLoopId? pc
  let payload ← readPinnedAll pc ByteArray.empty
  ownerIO pc (rawConnectionRecord payload perLoop acceptedLoop?)
  Runtime.PinnedConn.sendAll pc #[payload]

/-- **The raw-TCP serving control for the carrier-loop contracts.** It binds one listener — or the explicit
per-loop group when `LEANIN_PER_LOOP_LISTENERS` is set or `--per-loop-listeners` is given — serves the
requested connection count, and answers each accepted connection with the bytes it read, closing on the
peer's end of stream. Nothing protocol-shaped sits between the socket and the record: the record names the
payload the peer sent, the thread that ran the handler step, the shim's pump thread, and, on the group
route, the loop that accepted the connection.

Selectors, after `--carrier-server`: the first argument is the port (`0` chooses one), then `workers=<n>`,
`count=<n>`, `test-clock`, and `--per-loop-listeners[=handoff]`. `LEANIN_PER_LOOP_LISTENERS=handoff` forces
the single-acceptor fallback; any other value selects the automatic reuseport-or-fallback route.
`test-clock` selects printing the returned carrier-loop rows. Diagnostic:
`lake exe controls --carrier-server 0 workers=2 count=64 test-clock`. -/
def carrierServer (args : List String) : IO UInt32 := do
  let port : UInt16 :=
    match args with
    | p :: _ => (p.toNat?.getD 8080).toUInt16
    | [] => 8080
  let workers :=
    args.findSome? (fun a => (a.dropPrefix? "workers=").bind (fun n => n.toNat?)) |>.getD 1
  let count? := args.findSome? (fun a => (a.dropPrefix? "count=").bind (fun n => n.toNat?))
  let testClock := args.contains "test-clock"
  let groupSelector := args.contains "--per-loop-listeners"
  let envGate ← IO.getEnv "LEANIN_PER_LOOP_LISTENERS"
  let forceHandoff := args.contains "--per-loop-listeners=handoff" || envGate == some "handoff"
  let perLoop := groupSelector || forceHandoff || envGate.isSome
  let e ← Sched.Executor.new LeanIn.Task.Item 256 workers
  let hooks ← Runtime.Hooks.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr route => do
    IO.println s!"leanin server listening on {addr}"
    if perLoop then
      IO.println s!"perLoop|route={routeText route}"
  let body : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit := rawEchoConn hooks perLoop
  let (carriers, outcome) ←
    if perLoop then
      Runtime.serveGroupCarriers e hooks workers (Runtime.loopback port) count? forceHandoff announce
        (rawEchoPinned perLoop)
    else
      let prog : LeanIn.Task.EAsync IO.Error Unit := do
        let l ← monadLift (Runtime.Listener.bind (Runtime.loopback port))
        let addr ← monadLift (Runtime.Listener.sockName l)
        monadLift (IO.println s!"leanin server listening on {addr}")
        match count? with
        | some n => Runtime.serveNJoinShared hooks e l n body
        | none   => Runtime.serveForeverShared hooks e l body
      Runtime.runCarriersWait e workers prog
  if testClock then
    let rows ← carriers.loopObservations
    for row in rows do
      let owner :=
        match row.ownerTid with
        | some tid => s!"some:{tid}"
        | none     => "none"
      IO.println s!"loopObservation|worker={row.workerIndex}|owner={owner}|handle={row.nativeHandle}|polls={row.pollCount}"
  match outcome with
  | .ok _ => return 0
  | .error err =>
    IO.println s!"the accept loop ended: {err}"
    return 1

/-- **Read a clause's client socket until `want` bytes have arrived, the peer closes, or the bound fires.**

`want = some n` stops as soon as `n` bytes have accumulated; `want = none` reads to end of stream. The second
component says whether the bound fired. The bound is the invocation's own live-time bound — an invocation
bound, never a relation: it exists so a clause whose peer never answers cannot hang, and what it produced is
recorded so a bound-caused reading cannot pass as a peer-caused one. -/
private def clientRead (c : Std.Async.TCP.Socket.Client) (want : Option Nat)
    (bound : Std.Time.Millisecond.Offset) : Std.Async.Async (ByteArray × Bool) := do
  let readLoop : Std.Async.Async (ByteArray × Bool) := do
    let mut acc : ByteArray := ByteArray.empty
    let mut more := true
    while more do
      match ← c.recv? 65536 with
      | none => more := false
      | some bs =>
        acc := acc ++ bs
        match want with
        | some n => if acc.size ≥ n then more := false
        | none => pure ()
    return (acc, false)
  Std.Async.Async.race readLoop (do Std.Async.sleep bound; return (ByteArray.empty, true))

/-- **M3's evidence: time as an effect in a compiled machine, at the harness clock's stated instants.**

Two clauses in one invocation, each with its own listener, executor and `HarnessClock`, and each served by a
compiled machine whose close submission the run awaits through a `Join` cell (so the run holds until the
machine's terminal step, not its first suspension; the client's read to EOF observes the socket's closure). Clause one is `amDelayed` — read a request, `sleepRaw` `d` on the harness
clock, answer, close: the client must see nothing until the clock reaches `d`, and then the echo, so its
readings are the affirmative control for clause two's empty one. Clause two is `amStall` — a `recvTimeoutRaw`
race against the same stated instant: the client never sends, so the deadline wins, the connection ends with
nothing written, and `at` is the harness clock's own reading when the run has returned — the relation is `at`
equal to the stated instant, never a wall-clock measurement. The client is deliberately `Std.Async`'s, driven
by `Async.block` on this thread.

Records: `dl|` and `st|`, each with the stated instant, `at`, the bytes its client read (escaped as
`escBytes` does), `pendingAfter` (the harness clock's own outstanding-timer count), the server-side threads,
and the executor's holdings (`heldBefore` read while three items are deliberately queued).

Diagnostic: `lake exe controls --runtime-machine-time`. -/
def runtimeMachineTime : IO UInt32 := do
  let request : ByteArray := "tick tock".toUTF8
  let d : Std.Time.Millisecond.Offset := 30
  -- The machine and the deadline are armed with this millisecond offset; the records print the harness
  -- clock's own nanoseconds, so the stated instant is converted here.
  let dNs : Nat := d.val.toNat * 1000000
  let clientBound : Std.Time.Millisecond.Offset := 5000

  -- ================= clause one: a delayed answer (`dl|`) — sleepRaw on the harness clock =================
  let dlStart ← IO.monoNanosNow
  let hooks1 ← Runtime.Hooks.new
  let l1 ← Runtime.Listener.bind (Runtime.loopback 0)
  let keep1 ← IO.mkRef l1
  let addr1 ← Runtime.Listener.sockName l1
  let e1 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let srvTids1 ← IO.mkRef ([] : List UInt64)
  for _ in List.range 3 do e1.submit (LeanIn.Task.Item.ofAction (pure ()))
  let (heldBefore1, _) ← e1.observe
  let hc1 ← Runtime.HarnessClock.new
  let push1 := Runtime.sharedPush e1
  -- The reusable wake composition: arming from the loop's thread also nudges the parked driver through the
  -- inject (see `HarnessClock.clockWithWake`'s own note).
  let clock1 := Runtime.HarnessClock.clockWithWake hc1 push1
  let server1 : LeanIn.Task.EAsync IO.Error Unit := do
    srvTids1.modify (· ++ [← monadLift (IO.getTID : IO UInt64)])
    let c ← Runtime.Listener.accept l1 hooks1
    amDelayed c clock1 d
  let server1T ← IO.asTask (Runtime.runVirtual hc1 e1 server1) _root_.Task.Priority.dedicated
  let dlClient ←
    try
      Except.ok <$> Std.Async.Async.block (do
        let c ← Std.Async.TCP.Socket.Client.mk
        c.connect addr1
        c.send request
        let (bytes, bounded) ← clientRead c none clientBound
        if bounded then
          let _ ← try c.shutdown catch _ => pure ()
        return (bytes, bounded))
    catch e => pure (Except.error e)
  let (got1, bounded1) := match dlClient with
    | .ok rb => rb
    | .error _ => (ByteArray.empty, true)
  -- The run's own task is the completion barrier: `IO.wait` returns once the machine's terminal step has
  -- resolved the cell the run awaits, so the record below is taken after the run has returned. No grace
  -- rounds and no elapsed-time reading take part in that ordering.
  let dlOutcome ← IO.wait server1T
  let _ ← Runtime.Listener.sockName (← keep1.get)
  let at1Ns ← Runtime.HarnessClock.now hc1
  let pendingAfter1 ← Runtime.HarnessClock.pending hc1
  let tids1 ← srvTids1.get
  let distinct1 := distinctOf tids1
  let (inFlightAfter1, _) ← e1.observe
  let dlUs := ((← IO.monoNanosNow) - dlStart) / 1000
  match dlOutcome with
  | .error err => IO.println s!"dl|failed={err}"; return 1
  | .ok (.error err) => IO.println s!"dl|failed={err}"; return 1
  | .ok (.ok ()) =>
    IO.println s!"dl|delay={dNs}|at={at1Ns}|got={escBytes got1}|bounded={if bounded1 then "yes" else "no"}|pendingAfter={pendingAfter1}|carrierThreads={distinct1.length}|heldBefore={heldBefore1}|inFlightAfter={inFlightAfter1}|runUs={dlUs}"

  -- ================= clause two: a stalled peer (`st|`) — the recvTimeout race on the harness clock ==========
  let stStart ← IO.monoNanosNow
  let hooks2 ← Runtime.Hooks.new
  let l2 ← Runtime.Listener.bind (Runtime.loopback 0)
  let keep2 ← IO.mkRef l2
  let addr2 ← Runtime.Listener.sockName l2
  let e2 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let srvTids2 ← IO.mkRef ([] : List UInt64)
  for _ in List.range 3 do e2.submit (LeanIn.Task.Item.ofAction (pure ()))
  let (heldBefore2, _) ← e2.observe
  let hc2 ← Runtime.HarnessClock.new
  let push2 := Runtime.sharedPush e2
  let server2 : LeanIn.Task.EAsync IO.Error Unit := do
    srvTids2.modify (· ++ [← monadLift (IO.getTID : IO UInt64)])
    let c ← Runtime.Listener.accept l2 hooks2
    amStall c (Runtime.HarnessClock.clockWithWake hc2 push2) d
  let server2T ← IO.asTask (Runtime.runVirtual hc2 e2 server2) _root_.Task.Priority.dedicated
  let stClient ←
    try
      Except.ok <$> Std.Async.Async.block (do
        let c ← Std.Async.TCP.Socket.Client.mk
        c.connect addr2
        let (bytes, bounded) ← clientRead c none clientBound
        if bounded then
          let _ ← try c.shutdown catch _ => pure ()
        return (bytes, bounded))
    catch e => pure (Except.error e)
  let (got2, bounded2) := match stClient with
    | .ok rb => rb
    | .error _ => (ByteArray.empty, true)
  -- The run's own task is the completion barrier here too: `IO.wait` returns once the machine's terminal step
  -- has resolved the cell the run awaits, so the record below is taken after the run has returned. No grace
  -- rounds and no elapsed-time reading take part in that ordering.
  let stOutcome ← IO.wait server2T
  let _ ← Runtime.Listener.sockName (← keep2.get)
  let at2Ns ← Runtime.HarnessClock.now hc2
  let pendingAfter2 ← Runtime.HarnessClock.pending hc2
  let tids2 ← srvTids2.get
  let distinct2 := distinctOf tids2
  let (inFlightAfter2, _) ← e2.observe
  let stUs := ((← IO.monoNanosNow) - stStart) / 1000
  match stOutcome with
  | .error err => IO.println s!"st|failed={err}"; return 1
  | .ok (.error err) => IO.println s!"st|failed={err}"; return 1
  | .ok (.ok ()) =>
    IO.println s!"st|stall={dNs}|at={at2Ns}|clientGot={escBytes got2}|bounded={if bounded2 then "yes" else "no"}|pendingAfter={pendingAfter2}|carrierThreads={distinct2.length}|heldBefore={heldBefore2}|inFlightAfter={inFlightAfter2}|runUs={stUs}"
  return 0

/-- Throwaway, for W1's outbound direction and W3's acceptance: do `Std.Async`'s leaves work through the seam,
and do timers overlap on one carrier? Four tasks each awaiting a 50ms `Std.Async.sleep` should take about 50ms,
not 200 — which is what distinguishes a timer from `IO.sleep` (which blocks the thread). -/
def runtimeSleep : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let carrier ← IO.getTID
  let t0 ← IO.monoNanosNow
  let _ ← Runtime.run e (do
    let hs ← (List.range 4).mapM (fun _ =>
      LeanIn.Task.Async.spawn (Runtime.Leaf.awaitAsync hooks (Std.Async.sleep 50)))
    for h in hs do let _ ← LeanIn.Task.Async.await h
    pure ())
  let t1 ← IO.monoNanosNow
  IO.println s!"sleep   : 4 x 50ms via Std.Async on carrier {carrier}: {(t1 - t0) / 1000000}ms (serial would be 200ms)"
  return 0

/-- **SC6 — real work on the runtime, and the thread identities it ran on.**

One carrier: the driver, the spawned child's body, and the continuation that resumed after the external
completion are the *same* thread, and the client starts no thread of its own. The external completion is the
affirmative control that makes that measurement mean something: it finishes on a pool worker, its thread is
recorded, and all that thread does is enqueue — so the record can tell "one carrier" from "one thread because
nothing else was in the picture".

Every identity is read where it happens: inside the step that ran, and inside the completion that fired. -/
def runtimeThreads : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let caller ← IO.getTID
  let steps ← IO.mkRef ([] : List UInt64)
  let external ← IO.mkRef (0 : UInt64)
  let hooks ← Runtime.Hooks.new
  let step : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
    steps.modify (· ++ [← IO.getTID])
  -- A child spawned from inside the body and awaited, and an external completion from the pool.
  let child : LeanIn.Task.Async Nat := do
    let _ ← step
    return 11
  -- The completion is observed where it happens: in the task's own body, on the pool worker running it, so
  -- the conversion in `LeanIn.Runtime.Leaf` can be used unmodified.
  let ext ← IO.asTask (do external.set (← IO.getTID); IO.sleep 20; return (5 : Nat)) _root_.Task.Priority.dedicated
  let prog : LeanIn.Task.Async Nat := do
    let h ← LeanIn.Task.Async.spawn child
    let a ← LeanIn.Task.Async.await h
    let b ← Runtime.Leaf.awaitTask hooks ext
    let _ ← step
    return (a + b)
  let v ← Runtime.run e prog
  let st ← e.snapshot
  let ids := (← steps.get).map toString
  IO.println s!"exec|runtime|caller={caller}|steps=[{String.intercalate "," ids}]|external={← external.get}|value={v}|remaining={st.held}"
  return 0

/-- **SC4's scripted input.** The identity each position delivers, decided by the seed and the script name —
so the same inputs are reproducible from the seed, and the alternate script is a different *input* rather
than a different answer.

Position `3` is where the main script's failing task sits: it delivers identity `1`, and that is the one that
fails. The alternate delivers `2` there and is otherwise the same script, so the two traces differ by
construction rather than by chance. -/
def replayIdentity (seed : Nat) (script : String) (p : Nat) : Nat :=
  if p = 3 then (if script = "alternate" then 2 else 1)
  else (seed * 31 + p * 7) % 4 + 10

/-- **SC4 — replay a scripted run and record the canonical trace it produced.**

Every value is driven through the executor and read back out of it, and nothing here reads a clock or starts
a thread, so two runs of the same seed and script produce the same bytes. That identity is the whole claim,
and binding the failure to its own position and identity is what makes it a debugging contract rather than a
comparison of two similar strings. -/
def executorReplay (seed : Nat) (script : String) : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 1
  let mut trace : List String := []
  for p in List.range 5 do
    let id := replayIdentity seed script p
    e.submit id
    let got ← e.take
    let st ← e.snapshot
    match got with
    | some x =>
      if p = 3 then
        -- The staged failing body: the identity this position delivers is the one that fails, so the record
        -- carries the failure at its own position and identity rather than somewhere in the trace.
        trace := trace ++ [s!"op=fail|pos={p}|task={x}|out=error:seeded-failure"]
      else
        trace := trace ++ [s!"op=take|pos={p}|task={x}|out=taken{st.taken}"]
    | none =>
      trace := trace ++ [s!"op=take|pos={p}|task=-|out=none"]
  IO.println s!"exec|replay|seed={seed}|{String.intercalate ";" trace}"
  return 0

/-- **SC5 — the bounded ring, the LIFO allowance and the overflow, in two phases.**

Phase one submits `0..256` before taking any, so the 257th submission crosses the ring's capacity, and then
drains that whole batch. Phase two is a fresh tick — the allowance's clock — where two identities are staged
as FIFO work and a root local `spawn` puts `400` in the slot; each body then locally spawns the next, so the
three polls and the flush that follows them happen in one tick.

Nothing here writes a ring, slot or counter. Every value is read out of a public operation, and each slot
observation is the one the take reported at its own decision — which is what an allowance test that never
populated the slot cannot produce. -/
def executorQueue : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 1
  let staged ← IO.mkRef ([] : List Nat)
  let delivered ← IO.mkRef ([] : List Nat)
  let phase ← IO.mkRef ([] : List String)
  let fifo ← IO.mkRef ([] : List Nat)

  -- Phase one: stage the whole batch, then drain it.
  let batch : List Nat := List.range 257
  for x in batch do
    e.submit x
    staged.modify (· ++ [x])
  for _ in batch do
    match ← e.take with
    | some x => fifo.modify (· ++ [x]); delivered.modify (· ++ [x])
    | none   => pure ()
  phase.modify (· ++ ["batch-drained"])

  -- Phase two: a fresh tick, then two FIFO stagings and the root local spawn.
  e.tick
  phase.modify (· ++ ["tick-start"])
  e.submit 300
  staged.modify (· ++ [300])
  phase.modify (· ++ ["stage:300"])
  e.submit 301
  staged.modify (· ++ [301])
  phase.modify (· ++ ["stage:301"])
  e.spawn 400
  staged.modify (· ++ [400])
  phase.modify (· ++ ["spawn:400"])

  let lifo ← IO.mkRef ([] : List Nat)
  let flush ← IO.mkRef ([] : List Nat)
  let slotBefore ← IO.mkRef ([] : List String)
  let mut polls : Nat := 0
  let mut flushed : Bool := false
  let mut go := true
  while go do
    let r ← e.takeReport
    match r.item with
    | none => go := false
    | some x =>
      -- The scheduler's own observation at this decision, keyed by the poll count: a poll advances it, and
      -- the flush does not, because flushing the slot is not serving from it.
      match r.observed with
      | some o => slotBefore.modify (· ++ [s!"{polls}:{o}"])
      | none   => pure ()
      match r.served with
      | Sched.Served.slot    => lifo.modify (· ++ [x]); polls := polls + 1
      | Sched.Served.flushed => flushed := true; flush.modify (· ++ [x])
      | Sched.Served.queue   => if flushed then flush.modify (· ++ [x]) else pure ()
      -- This mode stages no pinned work, so a take the lane served cannot occur here.
      | Sched.Served.pinned  => pure ()
      delivered.modify (· ++ [x])
      -- The body that just ran: the chained continuations locally spawn the next of 401..403.
      if 400 ≤ x && x < 403 then
        e.spawn (x + 1)
        staged.modify (· ++ [x + 1])

  let st ← e.snapshot
  IO.println (s!"exec|queue|staged=[{String.intercalate "," ((← staged.get).map toString)}]"
    ++ s!"|phase={String.intercalate "," (← phase.get)}"
    ++ s!"|fifo=[{String.intercalate "," ((← fifo.get).map toString)}]"
    ++ s!"|lifo=[{String.intercalate "," ((← lifo.get).map toString)}]"
    ++ s!"|flush=[{String.intercalate "," ((← flush.get).map toString)}]"
    ++ s!"|slotBefore=[{String.intercalate "," (← slotBefore.get)}]"
    ++ s!"|delivered=[{String.intercalate "," ((← delivered.get).map toString)}]"
    ++ s!"|remaining={st.held}")
  return 0

/-- The decision kind's own name in SC21's record: the LIFO slot served it, the spent slot was cleared for the
shared list, the worker's pinned lane served it, or neither — the ring. -/
private def servedName : Sched.Served → String
  | Sched.Served.slot    => "slot"
  | Sched.Served.flushed => "flushed"
  | Sched.Served.queue   => "queue"
  | Sched.Served.pinned  => "pinned"

/-- **SC21 — a chain that keeps the LIFO slot occupied is interrupted at the allowance.**

The take's decision refreshes the allowance when it was not a slot serve, so `lifoPolls` counts *consecutive*
slot polls: a chain that keeps the slot filled is interrupted at the cap, while a chain that yields is not
demoted. This mode reads that schedule off one chain that never yields. The root is locally `spawn`ed, so it
takes the slot, and every link a take delivers is continued by locally `spawn`ing its successor, so the slot is
re-filled before the next decision; one marker is submitted to the ring before the chain starts, because a
flush has to have something of the ring's to serve.

Every value is read out of the executor's own take at its own decision: `served` is which way each decision
went, `observed` is the slot's occupant as that decision read it (`-` when it found the slot empty),
`delivered` is the item each take returned, in order, and `flushes` counts the decisions that cleared a spent
slot. `links` is this mode's chain length; `cap` is read from the pool's own allowance rather than stated here,
and `held`, `taken` and `pendingAfter` are the composition's accounting — work still held, work taken, and the
shared list's own length — so a flush that lost its item would show up in them. This mode writes no ring, slot
or counter, and reads no clock towards any relation: `runUs` is printed and never asserted.

Diagnostic: `lake exe controls --executor-lifo-turns`. -/
def executorLifoTurns : IO UInt32 := do
  -- The drive path's three identities: the chain is `first .. first + links - 1`, and the ring marker is
  -- submitted before the chain starts.
  let links : Nat := 12
  let first : Nat := 400
  let marker : Nat := 300
  let e ← Sched.Executor.new Nat 256 1
  let served ← IO.mkRef ([] : List String)
  let observed ← IO.mkRef ([] : List String)
  let delivered ← IO.mkRef ([] : List Nat)
  let mut flushes : Nat := 0
  let t0 ← IO.monoNanosNow
  e.submit marker
  e.spawn first
  let mut go := true
  while go do
    let r ← e.takeReport
    match r.item with
    | none => go := false
    | some x =>
      served.modify (· ++ [servedName r.served])
      observed.modify (· ++ [match r.observed with
        | some o => toString o
        | none   => "-"])
      delivered.modify (· ++ [x])
      if r.served == Sched.Served.flushed then flushes := flushes + 1
      -- The chain's step: the link this take delivered is continued by locally spawning its successor, which
      -- takes the slot again before the next decision. The last link and the ring marker have no successor.
      if first ≤ x && x < first + links - 1 then e.spawn (x + 1)
  let t1 ← IO.monoNanosNow
  let st ← e.snapshot
  let allowance := (st.workers[0]?.map (·.lifoCap)).getD 0
  IO.println (s!"lifoturn|cap={allowance}|links={links}"
    ++ s!"|served=[{String.intercalate "," (← served.get)}]"
    ++ s!"|observed=[{String.intercalate "," (← observed.get)}]"
    ++ s!"|delivered=[{String.intercalate "," ((← delivered.get).map toString)}]"
    ++ s!"|flushes={flushes}|held={st.held}|taken={st.taken}|pendingAfter={st.inject.length}"
    ++ s!"|runUs={(t1 - t0) / 1000}")
  return 0

/-- **The public worker-`0` take and report on pinned work.**

Each marker is staged only in worker `0`'s pinned lane, with the pool, the LIFO slot and the shared list empty,
so the driver's two public operations are read on one lane each: `takeReport` must return the staged item and
name the lane as its source, and `take` — which delegates to the same path — must return the next one. An item
that went missing, or a report that named another source, throws instead of printing a record, so the mode's
exit status is the assertion.

Before that, the same executor is asked for too many carriers at both public entry points: the group wrapper
with more carriers than workers, and `startCarriersFrom` with a nonempty range outside the workers. Each must be
refused with its own range error, before a carrier, listener, group start or bootstrap item exists. A call that
unexpectedly starts carriers is stopped and joined before the control fails, so a missing guard leaves no
threads behind.

Diagnostic: `lake exe controls --executor-pinned-take`. -/
def executorPinnedTake : IO UInt32 := do
  let e ← Sched.Executor.new Nat 256 2
  let ce ← Sched.Executor.new Task.Item 256 2
  -- The group wrapper refuses more carriers than the executor has workers before it creates a group start, a
  -- listener or a bootstrap item; `Executor.observe` is the public reading that nothing was enqueued or parked.
  -- A call that unexpectedly returns carriers is stopped and joined before the control fails, and the zero count
  -- bounds such a call to no accepted connections rather than a wait for clients.
  let groupAddr := Runtime.loopback 0
  let hooks ← Runtime.Hooks.new
  let groupBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun _ =>
    Runtime.Pinned.fail (IO.userError "carrier range control: a refused group call reached its body")
  let expectedGroup := s!"Runtime.serveGroupCarriers: 3 carriers exceed the executor's {ce.workerCount} workers"
  let before ← ce.observe
  let mut groupStarted : Option (Runtime.Carriers 256) := none
  let mut groupRefusal : Option IO.Error := none
  try
    let (c, _) ← Runtime.serveGroupCarriers ce hooks 3 groupAddr (some 0) false (fun _ _ => pure ()) groupBody
    groupStarted := some c
  catch ex =>
    groupRefusal := some ex
  let after ← ce.observe
  match groupStarted with
  | some c =>
      try c.stop catch _ => pure ()
      try c.join catch _ => pure ()
      throw (IO.userError s!"carrier range control: serveGroupCarriers with 3 carriers started carriers, expected {expectedGroup}")
  | none =>
      match groupRefusal with
      | some ex =>
          unless toString ex == expectedGroup do
            throw (IO.userError s!"carrier range control: serveGroupCarriers with 3 carriers refused with {ex}, expected {expectedGroup}")
          unless after == before do
            throw (IO.userError s!"carrier range control: serveGroupCarriers changed the executor's held/parked counts from ({before.1}, {before.2}) to ({after.1}, {after.2})")
      | none => pure ()
  -- A nonempty carrier range outside the executor's workers must be refused before any carrier exists, so it
  -- is safe to ask this executor directly: on refusal nothing was allocated or started, and on an unexpected
  -- success the started carriers are stopped and joined before the control fails, rather than leaked.
  let expectRefusal (first p : Nat) : IO Unit := do
    let expected := s!"Runtime.startCarriersFrom: carriers {first}..{first + p - 1} exceed the executor's {ce.workerCount} workers"
    let mut started : Option (Runtime.Carriers 256) := none
    let mut refusal : Option IO.Error := none
    try
      started := some (← Runtime.startCarriersFrom ce first p)
    catch ex =>
      refusal := some ex
    match started with
    | some c =>
        try c.stop catch _ => pure ()
        try c.join catch _ => pure ()
        throw (IO.userError s!"carrier range control: startCarriersFrom {first} {p} started carriers, expected {expected}")
    | none =>
        match refusal with
        | some ex =>
            unless toString ex == expected do
              throw (IO.userError s!"carrier range control: startCarriersFrom {first} {p} refused with {ex}, expected {expected}")
        | none => pure ()
  expectRefusal 2 1
  expectRefusal 1 2
  expectRefusal 3 1
  let itemText : Option Nat → String
    | some x => toString x
    | none   => "<none>"
  e.pushPinnedRaw 0 701
  let report ← e.takeReport
  e.pushPinnedRaw 0 702
  let taken ← e.take
  let reportItem := itemText report.item
  let reportSource := servedName report.served
  let takeItem := itemText taken
  unless report.item == some 701 do
    throw (IO.userError s!"pinned take control: takeReport returned {reportItem}, expected 701")
  unless report.served == Sched.Served.pinned do
    throw (IO.userError s!"pinned take control: takeReport reported {reportSource}, expected pinned")
  unless taken == some 702 do
    throw (IO.userError s!"pinned take control: take returned {takeItem}, expected 702")
  IO.println s!"pinnedtake|reportItem={reportItem}|reportSource={reportSource}|takeItem={takeItem}"
  return 0

/-- **SC22, the route clause's arm — where a step's deferred enqueue lands.**

One executor with two workers, and the two roles kept apart so that the arrival is a reading rather than a
race. Worker `1` is a genuinely started carrier through `Runtime.startCarriersFrom` — a dedicated thread running
the runtime carrier shift, its tid recorded in the carrier counters by that loop — and worker `0` has
**no** loop of its own: the invocation's thread stands in for it, placing the creator's step on worker `0`'s
queue and firing it with index `0`, which is the driver's own convention (`Runtime.blockOn` drives worker `0`
on the calling thread).

The creator's step is the task layer's own deferred registration: `Async.await` on a cell with no value yet,
run with worker `0`'s routes. It registers a continuation and returns, and what the registration holds is the
*waiter's* context — its token, its ambient context, and the runtime's route **table** — not a resolved route:
the route it will re-enqueue on is read when a worker fires it. The resolving step is an item on worker `1`'s
queue, delivered through the shared route and fired by worker `1`'s carrier — a peer thread relative to the
creator — which resolves that cell with **its own** route, so the deferred continuation is delivered as an item
on worker `1`'s own queue, and then reads the composition's own pools. Reading them inside the resolving step,
before that step returns, is what makes the pool a reading of an enqueue rather than of a race: worker `1`
cannot take from its own queue while it is inside the step, and worker `0` has no loop to take with.

**The completion clause's arm — a chain across carriers that must complete.** One executor with two started
carriers. The creator's root is delivered through the shared route, and it delivers its link the same way, so a
peer carrier runs the link rather than the creator. The creator holds inside its own step until that link has
started, which is what keeps the link out of the creator's own reach — a carrier inside a step cannot take from
the shared list — and the link holds until the creator's carrier is **parked**, read from the composition's own
`parked` count, so the completion arrives at a wait that the wake has to reach. The link's completion resolves
the creator's cell, and the creator's continuation runs wherever that resolution's route sends it.

Both arms' waits are **round counts**, never clocks: a round is one read of a cell the composition owns
(`Join.value?`'s acquire load of the published value, or `Executor.observe`'s locked observation), so an
expiry is a reading — `resolverRounds` and `completionRounds` at the bound — and not a hang, and the shell's
watchdog stays only a hang bound. The bound is larger than the dispatch-only modes' 20000 because these arms
wait for a dedicated thread's *first shift* and for an item to be taken and run on it: thousands of rounds'
worth of work rather than one wake, which is what the record's round fields let a reader see.

Diagnostic: `lake exe controls --executor-route [--bound N]`. -/
def executorRoute (bound : Nat) : IO UInt32 := do
  let runStart ← IO.monoNanosNow
  -- the two roles of the route arm, and the two workers they run on: distinct, which is the clause's premise
  let creatorIdx : Nat := 0
  let firerIdx : Nat := 1
  let er ← Sched.Executor.newMetered Task.Item 256 2
  -- worker 0's loop is this thread, playing the driver's part; worker 1 is a runtime-owned carrier
  let creatorTid ← IO.getTID
  let carriers ← Runtime.startCarriersFrom er firerIdx 1
  -- the firing worker's identity, from the carrier counters' own tid, recorded as its loop began
  let mut firerTid : UInt64 := 0
  let mut tidRounds : Nat := 0
  while firerTid == 0 && tidRounds < bound do
    let cs := (← er.metrics).getD []
    firerTid := (cs[firerIdx]?.map (·.tid)).getD 0
    tidRounds := tidRounds + 1
  let poolAt (s : Sched.Snapshot Task.Item 256) (i : Nat) : Nat :=
    (s.workers[i]?.map (·.inFlight)).getD 0
  let cell ← Task.Join.new (α := Unit)
  let tokCreator ← Task.Cancel.new
  let tokResolver ← Task.Cancel.new
  let creatorPoolAfter ← IO.mkRef (0 : Nat)
  let firerPoolAfter ← IO.mkRef (0 : Nat)
  let pendingAfter ← IO.mkRef (0 : Nat)
  let continuationTid ← IO.mkRef (0 : UInt64)
  let continuationRuns ← IO.mkRef (0 : Nat)
  -- The mode's own two gates, as cells rather than bare flags: every wait below reads them through the
  -- cell's acquire load, so a round is one atomic read — the shape `--runtime-carriers`' round counts have — and
  -- a write by the peer is visible to the reader rather than left to a spin over an unsynchronised field.
  let resolvedCell ← Task.Join.new (α := Unit)
  let continuationCell ← Task.Join.new (α := Unit)
  let before ← er.snapshot
  let creatorPoolBefore := poolAt before creatorIdx
  let firerPoolBefore := poolAt before firerIdx
  -- the creator: worker 0's own deferred registration. The continuation it leaves is delivered *as an item*
  -- by the step that resolves the cell, on that step's own route.
  let creatorProg : Task.Async Unit := Task.Async.await (⟨cell, tokCreator⟩ : Task.Task Unit)
  let creatorItem := Task.Item.ofIndexed (some tokCreator)
    (fun _ => Runtime.fired tokCreator er creatorProg (fun _ ctx' => do
      continuationTid.set (← IO.getTID)
      continuationRuns.modify (· + 1)
      Task.Join.resolve continuationCell ctx'.resume ()) creatorIdx)
  er.submitLocal creatorIdx (Task.Item.sendable creatorItem)
  match ← er.takeFor creatorIdx with
  | some it => it.fireWith creatorIdx
  | none    => pure ()
  -- the resolver: fired by the peer carrier, resolving the cell — which delivers the creator's continuation as
  -- an item on *this* worker's own route, its local pool — and then reading the pools before it returns
  let resolverProg : Task.Async Unit := ⟨fun k ctx => do
    Task.Join.resolve cell ctx.resume ()
    let s ← er.snapshot
    creatorPoolAfter.set (poolAt s creatorIdx)
    firerPoolAfter.set (poolAt s firerIdx)
    pendingAfter.set s.inject.length
    Task.Join.resolve resolvedCell ctx.resume ()
    k () ctx⟩
  let resolverItem := Task.Item.ofIndexed (some tokResolver)
    (fun i => Runtime.fired tokResolver er resolverProg (fun _ _ => pure ()) i)
  match ← er.pushInject (Task.Item.sendable resolverItem) with
  | .ok () => pure ()
  | .error _ =>
      -- A refused stimulus would leave the resolver never fired and this arm waiting on it, so retire the
      -- staged executor and its carrier before reporting the setup failure.
      er.stop
      try carriers.join catch _ => pure ()
      throw (IO.userError "controls: the route arm's shared push was refused")
  let mut resolverRounds : Nat := 0
  let mut resolvedNow := false
  while !resolvedNow && resolverRounds < bound do
    resolvedNow := (← Task.Join.value? resolvedCell).isSome
    if !resolvedNow then resolverRounds := resolverRounds + 1
  -- worker 0 has no loop: whatever landed in its own pool is taken here, by this thread, so "it landed on
  -- the creator's pool" is what the run reads rather than something inferred from where the item ran
  match ← er.takeFor creatorIdx with
  | some it => it.fireWith creatorIdx
  | none    => pure ()
  let mut contRounds : Nat := 0
  let mut contNow := false
  while !contNow && contRounds < bound do
    contNow := (← Task.Join.value? continuationCell).isSome
    if !contNow then contRounds := contRounds + 1
  let routeUs := ((← IO.monoNanosNow) - runStart) / 1000
  er.stop
  try carriers.join catch _ => pure ()
  IO.println s!"sc22cfg|bound={bound}|p=2|creator={creatorIdx}|firer={firerIdx}"
  IO.println (s!"route|creator={creatorIdx}|firer={firerIdx}|p=2"
    ++ s!"|creatorPoolBefore={creatorPoolBefore}|creatorPoolAfter={← creatorPoolAfter.get}"
    ++ s!"|firerPoolBefore={firerPoolBefore}|firerPoolAfter={← firerPoolAfter.get}"
    ++ s!"|pendingAfter={← pendingAfter.get}|creatorTid={creatorTid}|firerTid={firerTid}"
    ++ s!"|continuationTid={← continuationTid.get}|continuationRuns={← continuationRuns.get}"
    ++ s!"|resolverRounds={resolverRounds}|bound={bound}|runUs={routeUs}")
  -- the completion arm, on its own executor so the two arms' parked counts cannot see each other
  let crossStart ← IO.monoNanosNow
  let ec ← Runtime.Executor.newMetered 256 2
  let hc := Runtime.handle ec
  let c ← Runtime.startCarriers ec 2
  let tokCross ← Task.Cancel.new
  let childStarted ← Task.Join.new (α := Unit)
  let childTid ← IO.mkRef (0 : UInt64)
  let creatorTidX ← IO.mkRef (0 : UInt64)
  let continuationTidX ← IO.mkRef (0 : UInt64)
  let creatorRuns ← IO.mkRef (0 : Nat)
  let childRuns ← IO.mkRef (0 : Nat)
  let continuationRunsX ← IO.mkRef (0 : Nat)
  let waiterParked ← IO.mkRef (0 : Nat)
  let finished ← Task.Join.new (α := Unit)
  -- the link, delivered through the shared route: it records where it ran, then holds until the creator's
  -- carrier is parked. Neither link is inside a park when the hold begins, so the first nonzero reading of
  -- the composition's own parked count is the creator's — the wait the completion has to reach.
  let childProg : Task.Async Unit := do
    let push ← Task.Async.push
    Task.Async.ofIO do
      childTid.set (← IO.getTID)
      childRuns.modify (· + 1)
      Task.Join.resolve childStarted push ()
    Task.Async.ofIO do
      let mut seen : Nat := 0
      let mut i : Nat := 0
      while seen == 0 && i < bound do
        let (_, pk) ← ec.observe
        seen := pk
        i := i + 1
      waiterParked.set seen
  let creatorProg : Task.Async Unit := do
    let h ← Runtime.Handle.spawn hc Runtime.Priority.normal childProg
    -- hold inside this step until the link has started, so the link is a peer carrier's to take
    Task.Async.ofIO do
      let mut seen := false
      let mut i : Nat := 0
      while !seen && i < bound do
        seen := (← Task.Join.value? childStarted).isSome
        if !seen then i := i + 1
    let _ ← Task.Async.await h
    pure ()
  let creatorItem := Task.Item.ofIndexed (some tokCross)
    (fun i => do
      creatorTidX.set (← IO.getTID)
      creatorRuns.modify (· + 1)
      Runtime.fired tokCross ec creatorProg (fun _ ctx' => do
        continuationTidX.set (← IO.getTID)
        continuationRunsX.modify (· + 1)
        Task.Join.resolve finished ctx'.resume ()) i)
  match ← ec.pushInject (Task.Item.sendable creatorItem) with
  | .ok () => pure ()
  | .error _ =>
      -- A refused stimulus would leave the completion the arm waits for never produced; retire the carriers
      -- before reporting the setup failure.
      c.stop
      throw (IO.userError "controls: the crossing arm's shared push was refused")
  let mut completionRounds : Nat := 0
  while (← Task.Join.value? finished).isNone && completionRounds < bound do
    completionRounds := completionRounds + 1
  let completed := (← Task.Join.value? finished).isSome
  let ctid ← creatorTidX.get
  let chid ← childTid.get
  let ktid ← continuationTidX.get
  let crossed := chid != 0 && ctid != 0 && chid != ctid
  let cruns ← creatorRuns.get
  let chruns ← childRuns.get
  let kruns ← continuationRunsX.get
  let wp ← waiterParked.get
  -- the readings are taken before the stop: a stop drains, and what a drain runs is not what the chain did
  c.stop
  c.join
  let (heldAfter, _) ← ec.observe
  let crossUs := ((← IO.monoNanosNow) - crossStart) / 1000
  IO.println (s!"crossing|p=2|completed={if completed then 1 else 0}"
    ++ s!"|creatorRuns={cruns}|childRuns={chruns}|continuationRuns={kruns}"
    ++ s!"|crossed={if crossed then 1 else 0}|waiterParked={wp}"
    ++ s!"|creatorTid={ctid}|childTid={chid}|continuationTid={ktid}"
    ++ s!"|completionRounds={completionRounds}|bound={bound}|heldAfterStop={heldAfter}|runUs={crossUs}")
  (← IO.getStdout).flush
  return 0

/-- **The timeout's loser, on harness clocks only.**

A computation spawned under a deadline at virtual instant 10 records that it started, sleeps to instant 30, and
would record that it resumed; the root stays live to instant 50, so the loser's own wake has the run rather than
waiting behind the root. `after=false` at instant 50 is the claim — the loser recorded nothing after its wake
because the deadline that won stopped it. `start=true` says the same recorder saw the loser begin, which is a
control for that recorder rather than for the `after` detector.

The `after` detector's affirmative control is the same action, executed for real on a separate harness clock:
`recordAfter` appends `"after"`, a virtual sleep runs it on a clean clock, and the same `List.contains` reads
that marker through the same event reference before the reference is cleared for the losing run. The two
readings differ only in whether the action ran, so an absent marker is about the loser and not about a detector
that cannot fire. Nothing here reads a live clock, sleeps for real or touches the loop.

Diagnostic: `lake exe controls --runtime-time-loser`; the same record is the last row of `--runtime-time`. -/
def timeoutLoserObservation : IO Unit := do
  let events ← IO.mkRef ([] : List String)
  let recordAfter : LeanIn.Task.Async Unit :=
    LeanIn.Task.Async.ofIO (events.modify (· ++ ["after"]) : IO Unit)
  -- The detector's affirmative control, on its own clock: the same action, the same reference, the same read.
  let hcControl ← Runtime.HarnessClock.new
  let cControl := Runtime.HarnessClock.clock hcControl
  let eControl ← Sched.Executor.new LeanIn.Task.Item 256 1
  let _ ← Runtime.runVirtual hcControl eControl (do
    Runtime.Time.sleep cControl 5
    recordAfter)
  let afterDetectedWhenPresent := (← events.get).contains "after"
  events.set []
  -- The losing run: the deadline wins at instant 10, the loser sleeps to instant 30 and takes the same action
  -- after it, and the root stays live past the loser's wake.
  let hcLoser ← Runtime.HarnessClock.new
  let cLoser := Runtime.HarnessClock.clock hcLoser
  let eLoser ← Sched.Executor.new LeanIn.Task.Item 256 1
  let loser : LeanIn.Task.Async Unit := do
    events.modify (· ++ ["start"])
    Runtime.Time.sleep cLoser 30
    recordAfter
  let outcome ← Runtime.runVirtual hcLoser eLoser (do
    let outcome ← Runtime.Time.withTimeout cLoser 10 loser
    Runtime.Time.sleep cLoser 40
    pure outcome)
  let advanced ← Runtime.HarnessClock.now hcLoser
  let recorded ← events.get
  let started := recorded.contains "start"
  let after := recorded.contains "after"
  let outcomeStr := match outcome with | none => "none" | some _ => "some"
  IO.println s!"timeoutLoser|outcome={outcomeStr}|start={started}|after={after}|advanced={advanced}|afterDetectedWhenPresent={afterDetectedWhenPresent}"

/-- **W3's evidence: timers on our carriers.**

`n` sleepers and one late spawn, with the *order* of the events doing the work a clock would otherwise be asked
to do. Every sleeper records that it started before it sleeps and that it woke afterwards, and a task spawned
while all `n` sleeps are pending records that it ran. If the sleeps occupied the carrier rather than parking on
a timer, the first sleeper's wake would land between the first two starts — so "everything before the first
wake is a start" *is* the overlap, read from the recorded order and not from elapsed time. The two timeout
outcomes are deterministic for the same reason: one inner computation never finishes and must time out, the
other finishes immediately and must not. The measured row is printed and never asserted, for the reason the
socket check gives.

The last record is the timeout's other half, read from harness clocks rather than from elapsed time:
`timeoutLoserObservation` runs the loser and its detector's affirmative control, and prints the same record the
dedicated `--runtime-time-loser` mode prints.

Diagnostic: `lake exe controls --runtime-time`. -/
def runtimeTime : IO UInt32 := do
  let n := 16
  let d : Std.Time.Millisecond.Offset := 50
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let ev ← IO.mkRef ([] : List String)
  let firstWakeOf (xs : List String) : Nat :=
    (xs.findIdx? (fun s => s.startsWith "wake:")).getD xs.length
  let overlaps (xs : List String) : Bool :=
    let w := firstWakeOf xs
    let startsBefore (ys : List String) : Nat := (ys.filter (fun s => s.startsWith "start:")).length
    w != 0 && startsBefore (xs.take w) == startsBefore xs
  let wakeCount (xs : List String) : Nat :=
    (xs.filter (fun s => s.startsWith "wake:")).length
  let sleeper : Nat → LeanIn.Task.Async Unit := fun i => do
    ev.modify (· ++ [s!"start:{i}"])
    Runtime.Time.sleep clock d
    ev.modify (· ++ [s!"wake:{i}"])
  let t0 ← IO.monoNanosNow
  let _ ← Runtime.run e (do
    let hs ← (List.range n).mapM (fun i => LeanIn.Task.MonadAsync.spawn (sleeper i))
    let late ← LeanIn.Task.MonadAsync.spawn (ev.modify (· ++ ["ran:late"]))
    hs.forM (fun h => LeanIn.Task.MonadAwait.await h)
    LeanIn.Task.MonadAwait.await late)
  let t1 ← IO.monoNanosNow
  let events ← ev.get
  let firstWake := firstWakeOf events
  let overlap := overlaps events
  let lateBeforeWake := decide ((events.findIdx? (· == "ran:late")).getD events.length < firstWake)
  let wakes := wakeCount events
  -- the detectors' own controls: the same two readings on deliberately wrong orders
  let blockingOrder := (List.range 4).flatMap (fun i => [s!"start:{i}", s!"wake:{i}"])
  let blockingOrderOverlaps := overlaps blockingOrder
  let missingWakeWakes := wakeCount (events.filter (fun s => s != "wake:0"))
  let (hit, miss) ← Runtime.run e (do
    let hit ← Runtime.Time.withTimeout clock 50 (Runtime.Time.never : LeanIn.Task.Async Unit)
    let miss ← Runtime.Time.withTimeout clock 200 (pure 7)
    return (hit, miss))
  -- The task layer's first-writer-wins law, and the timeout's own loser actually happening. The two writes are
  -- issued in order rather than raced, because which of two racing writers wins is a scheduling fact and this
  -- is a claim about the operation: the first value stays and the second is ignored. The `withTimeout` below
  -- is the integration half — the computation finishes, its 5 ms timer fires during the 40 ms after it, and
  -- the late write changes nothing. A `Join.resolve` in either position would raise out of the driver instead,
  -- so arriving at the print at all is part of the evidence.
  let (firstWins, lateTimerIgnored) ← Runtime.run e (do
    let cell ← LeanIn.Task.Join.new
    -- The writes are issued from this step, so each delivers on this step's own route.
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Join.resolveFirst cell push (some 1)
    LeanIn.Task.Join.resolveFirst cell push (some 2)
    let token ← (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
    let first ← LeanIn.Task.Async.await (show LeanIn.Task.Task (Option Nat) from ⟨cell, token⟩)
    let late ← Runtime.Time.withTimeout clock 5 (pure 7)
    Runtime.Time.sleep clock 40
    return (first, late))
  -- Two baselines, and they are not the same kind of thing. The first is like-for-like: the same sixteen sleeps,
  -- *concurrently*, on the stock pool, one `IO.asTask` each — the shipped way to run something off the calling
  -- thread, and the number ours should be read against. The second issues the same waits one after another on
  -- one thread; it is not a baseline for "faster", it is what not overlapping them costs, and it belongs beside
  -- the first as the reason the first exists.
  let t2 ← IO.monoNanosNow
  let ts ← (List.range n).mapM (fun _ => IO.asTask (IO.sleep 50) _root_.Task.Priority.default)
  for t in ts do let _ ← IO.wait t
  let t3 ← IO.monoNanosNow
  let t4 ← IO.monoNanosNow
  for _ in List.range n do IO.sleep 50
  let t5 ← IO.monoNanosNow
  let hitStr := match hit with | none => "none" | some _ => "some"
  let missStr := match miss with | none => "none" | some v => s!"some:{v}"
  let firstStr := match firstWins with | none => "none" | some v => s!"some:{v}"
  let lateStr := match lateTimerIgnored with | none => "none" | some v => s!"some:{v}"
  IO.println s!"time|sleepers={n}|overlap={overlap}|lateBeforeWake={lateBeforeWake}|wakes={wakes}|timeoutHit={hitStr}|timeoutMiss={missStr}|firstWins={firstStr}|lateTimerIgnored={lateStr}|sleepUs={(t1 - t0) / 1000}"
  IO.println s!"timebase|stockPoolSleepUs={(t3 - t2) / 1000}|serialSleepUs={(t5 - t4) / 1000}"
  IO.println s!"timectl|blockingOrderOverlaps={blockingOrderOverlaps}|missingWakeWakes={missingWakeWakes}"
  -- The timeout's other half, read only through harness clocks; the record is the same one the dedicated
  -- `--runtime-time-loser` mode prints.
  timeoutLoserObservation
  return 0

/-- **The timeout's loser alone, with no live clock in the process.**

The dedicated mode for the timeout-cancellation behaviour check: it prints the `timeoutLoser|` record and runs
nothing else — no live clock, no real sleep, no socket, no metered W3 work — so a reading from it cannot be
attributed to the live half of `--runtime-time`.

Diagnostic: `lake exe controls --runtime-time-loser`. -/
def runtimeTimeLoser : IO UInt32 := do
  timeoutLoserObservation
  return 0

/-- A read's outcome as the read-deadline record prints it: the bytes as text, `end` for an orderly end of
stream, the failure otherwise, and `timeout` when a stall deadline won. -/
private def readDeadlineText (r : Except IO.Error (Option ByteArray)) : String :=
  match r with
  | .ok (some bytes) =>
    match String.fromUTF8? bytes with
    | some s => if s.isEmpty then "<empty>" else s
    | none   => "invalid"
  | .ok none  => "end"
  | .error e  => s!"error:{e}"

/-- Drive the loop until `ref` holds a reading. `fuel` bounds a fixture that never completes; the bound is a
defect of the invocation, not a scenario outcome, and the shell reports it as a setup error. -/
private partial def driveUntilRead (ref : IO.Ref (Option String)) (fuel : Nat) : IO Bool := do
  match ← ref.get with
  | some _ => return true
  | none   =>
    if fuel == 0 then return false
    let _ ← Runtime.Io.driveOnce false
    driveUntilRead ref (fuel - 1)

/-- **The read-deadline client: a stall expires on a parked read, then the read's bytes are read again.**

The order is scripted through the driver's public entry points rather than decided by socket timing, so the
race the defect lives in — whether the read's completion is dispatched before or after the caller resubmits —
is not left to a reader thread:

* the affirmative control reads the payload normally: one byte, then the remainder under a stall deadline far
  beyond the run, so no sweep intervenes;
* the expiring run reads one byte, lets the still-armed read move the payload's remainder into the shim's own
  buffer, then submits a stall read whose deadline is already due and runs the driver once; the sweep takes
  that read's registration and resumes it as timed out. A second driver step applies the queued submission,
  which hands the buffered bytes to the completion whose registration the sweep just took, and a third read
  then asks the same connection for what is left.

Nothing here withdraws, repairs or re-delivers anything: the sweep, the submission and the read are the
production operations, and the mode only decides when the driver runs. -/
private def readDeadlineProg (port : UInt16)
    (head1 control head2 : IO.Ref (Option String)) (expired : IO.Ref Bool)
    (afterExpiry : IO.Ref (Option String)) : LeanIn.Task.EAsync IO.Error Unit := do
  -- The affirmative control: the same two reads on a fresh connection, and no expiry.
  let c1 ← Runtime.Io.connect (Runtime.loopback port) 5000
  monadLift (Runtime.Io.recvRaw c1 1 (fun r => head1.set (some (readDeadlineText r))))
  let _ ← monadLift (driveUntilRead head1 64)
  monadLift (Runtime.Io.recvStallRaw c1 600000 64 (fun r =>
    control.set (some (match r with
      | none   => "timeout"
      | some r => readDeadlineText r))))
  let _ ← monadLift (driveUntilRead control 64)
  let _ ← monadLift (Runtime.Io.closeRaw c1)
  -- The expiring run.
  let c2 ← Runtime.Io.connect (Runtime.loopback port) 5000
  monadLift (Runtime.Io.recvRaw c2 1 (fun r => head2.set (some (readDeadlineText r))))
  let _ ← monadLift (driveUntilRead head2 64)
  -- The read completed, but the shim's handle stays armed; one non-blocking iteration moves the payload's
  -- remainder into its buffer, where it waits with no read pending until the next submission.
  let _ ← monadLift (Runtime.npUvRunNowait : IO UInt32)
  monadLift (Runtime.Io.recvStallRaw c2 0 64 (fun r =>
    match r with
    | none   => expired.set true
    | some _ => expired.set false))
  -- The sweep closes the read's slot and resumes it as timed out; the submission is still queued.
  let _ ← monadLift (Runtime.Io.driveOnce true)
  -- Applying the submission hands the buffered bytes to that completion. Its registration is gone.
  let _ ← monadLift (Runtime.Io.driveOnce false)
  monadLift (Runtime.Io.recvRaw c2 64 (fun r => afterExpiry.set (some (readDeadlineText r))))
  let _ ← monadLift (driveUntilRead afterExpiry 64)
  let _ ← monadLift (Runtime.Io.closeRaw c2)
  pure ()

/-- **The read-deadline fixture's client.** One process, two connections to the same local peer: the
affirmative control and the expiring run above. Prints one `readDeadline|` record per run, with the raw
registry's live count after both, which must be zero (no registration was stranded by the sweep).

Diagnostic: `lake exe controls --runtime-read-deadline --port <port> --payload <text>`; the peer sends
`payload` and closes. -/
def runtimeReadDeadline (args : List String) : IO UInt32 := do
  let portStr := match argValue args "--port" with
    | some v => some v
    | none   => argAfter args "--port"
  let payload := match argValue args "--payload" with
    | some v => v
    | none   => (argAfter args "--payload").getD ""
  let portNat := (portStr.bind String.toNat?).getD 0
  if portNat == 0 || portNat > 65535 || payload.isEmpty then
    throw (IO.userError "runtimeReadDeadline: --port (1-65535) and --payload are required")
  let head1 ← IO.mkRef (none : Option String)
  let control ← IO.mkRef (none : Option String)
  let head2 ← IO.mkRef (none : Option String)
  let expired ← IO.mkRef false
  let afterExpiry ← IO.mkRef (none : Option String)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let _ ← Runtime.run e (readDeadlineProg portNat.toUInt16 head1 control head2 expired afterExpiry)
  let h1 := (← head1.get).getD "missing"
  let ctrl := (← control.get).getD "missing"
  let h2 := (← head2.get).getD "missing"
  let after := (← afterExpiry.get).getD "missing"
  let exp := ← expired.get
  let registry ← Runtime.Io.npRawCount
  IO.println s!"readDeadline|run=control|head={h1}|rest={ctrl}|expired=false|registry={registry.toNat}"
  IO.println s!"readDeadline|run=expiry|head={h2}|rest={after}|expired={exp}|registry={registry.toNat}"
  return 0

/-- **A deadline that fires from inside the computation it times out.**

The deadline is armed at virtual instant 10,000,000 ns — the 10 ms API offset converted to the harness clock's
nanoseconds — before the child's first step is taken, and the child advances the
harness clock *while it is executing*: the fire runs on the child's own step, cancels the child's handle and
resolves the outer cell with `none`, and only then does the child return. Cancellation is therefore the first
writer to the child's handle, and the ordinary completion path that follows it is the second — so completing a
cancelled child must keep the first outcome, and the public timeout must return `none` rather than failing the
driver the run goes through.

`observeFailure` is the detector for a failure escaping the run. It is invoked on a deliberately thrown
`IO.Error` first, in the same invocation, so `failureDetectedWhenPresent=true` says the detector sees an escaped
failure at all; the overlap run is then read through that already-fired detector. The remaining fields are what
the child itself did: that it started, that advancing the clock from inside it actually fired the armed
deadline (`HarnessClock.advance` reports whether it had a pending timer to run), and that it returned.
`harnessAt=10000000` is the harness clock's own reading afterwards, in nanoseconds. The failure text is not
classified, only its presence.

Nothing here reads a live clock, sleeps for real or touches the loop: one carrier and one `HarnessClock`,
advanced by the child's own step.

Diagnostic: `lake exe controls`. -/
def controlTimeoutOverlap : IO Unit := do
  let observeFailure {α : Type} (act : IO α) : IO (Except IO.Error α) := do
    try
      return .ok (← act)
    catch e =>
      return .error e
  -- The detector's affirmative control, ahead of the reading it is a detector for.
  let sentinel := IO.userError "timeout overlap control: deliberate sentinel"
  let failureDetectedWhenPresent := match ← observeFailure (throw sentinel : IO Unit) with
    | .error _ => true
    | .ok _    => false
  let childStarted ← IO.mkRef false
  let timerAdvancedFromChild ← IO.mkRef false
  let childReturned ← IO.mkRef false
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let child : LeanIn.Task.Async Unit := do
    childStarted.set true
    -- Armed at 10 ms by the `withTimeout` below — instant 10000000 on the harness clock — and fired from
    -- inside the computation it times out.
    let advanced ← Runtime.HarnessClock.advance hc
    timerAdvancedFromChild.set advanced
    childReturned.set true
  let observed ← observeFailure (Runtime.runVirtual hc e (Runtime.Time.withTimeout clock 10 child))
  let started ← childStarted.get
  let advancedFromChild ← timerAdvancedFromChild.get
  let returned ← childReturned.get
  let harnessAt ← Runtime.HarnessClock.now hc
  let outcomeStr := match observed with
    | .error _      => "error"
    | .ok none      => "none"
    | .ok (some ()) => "some"
  let record := s!"timeoutOverlap|childStarted={started}|timerAdvancedFromChild={advancedFromChild}|childReturned={returned}|harnessAt={harnessAt}|outcome={outcomeStr}|failureDetectedWhenPresent={failureDetectedWhenPresent}"
  IO.println record
  (← IO.getStdout).flush
  unless failureDetectedWhenPresent do
    throw (IO.userError s!"timeout overlap control: the failure detector missed a deliberately thrown error ({record})")
  unless started && advancedFromChild && returned && harnessAt == 10_000_000 do
    throw (IO.userError s!"timeout overlap control: the child did not advance the armed deadline from its own step and return at instant 10000000 ns ({record})")
  unless outcomeStr == "none" do
    throw (IO.userError s!"timeout overlap control: the deadline's first-wins outcome was not none ({record})")

/- **Two loop contexts in one process.**

`c/netuv.c` keeps every mutable loop object in a `loop_ctx`: the libuv loop and its handles, the connection
slot table, the submission and event queues, the raw registry, the resolve state, the signal watcher and the
timing-wheel timer. The legacy `np_uv_*` exports drive one default context, and the `np_uv_ctx_*` exports
drive a context made by `np_uv_ctx_new`. This mode is the public boundary for that split: it creates two
contexts, binds one loopback listener in each, queues one connect in each, and reads each context's own event
queue.

A connection id is a process-wide generation plus a slot, so the accepted ids in the two contexts must differ
even though both start from an empty slot table. Both loops run before either event queue is read, so a queue
shared across contexts would hold both contexts' records when the first queue is read, rather than looking
empty because the other loop never ran; each queue must then contain exactly its own accept and its own
connect token. The mode then frees the first context and makes a second connection through the second, which
proves teardown released only the freed context's handles and state.

Diagnostic: `lake exe controls --per-loop-context`. -/
@[extern "np_uv_ctx_new"] opaque npUvCtxNew : IO UInt64
@[extern "np_uv_ctx_free"] opaque npUvCtxFree (ctx : UInt64) : IO UInt32
@[extern "np_uv_ctx_start"] opaque npUvCtxStart (ctx : UInt64) (port : UInt32) : IO UInt32
@[extern "np_uv_ctx_connect"] opaque npUvCtxConnect (ctx : UInt64) (addr port token timeout : UInt32) : IO UInt32
@[extern "np_uv_ctx_run_nowait"] opaque npUvCtxRunNowait (ctx : UInt64) : IO UInt32
@[extern "np_uv_ctx_events"] opaque npUvCtxEvents (ctx : UInt64) : IO (Array UInt32)

/-- The flat `(kind, connection, argument)` array a context's event queue drains to, grouped into records. -/
def shimEventTriples (flat : Array UInt32) : Array (Nat × Nat × Nat) :=
  (List.range (flat.size / 3)).toArray.map fun k =>
    let i := k * 3
    (flat[i]!.toNat, flat[i+1]!.toNat, flat[i+2]!.toNat)

/-- Every accepted connection an event record names (`kind = 1`). -/
def shimAcceptIds (evs : Array (Nat × Nat × Nat)) : List Nat :=
  evs.toList.filterMap fun e =>
    match e with
    | (1, conn, _) => some conn
    | _ => none

/-- The connection a completion of `kind` carrying `token` names, if any (`kind = 8` is a connect success). -/
def shimConnFor (evs : Array (Nat × Nat × Nat)) (kind token : Nat) : Option Nat :=
  (evs.toList.filterMap fun e =>
    match e with
    | (k, conn, t) => if k == kind && t == token then some conn else none).head?

/-- Run one context's loop a bounded number of non-blocking passes without draining its event queue. -/
def runShimContext (ctx : UInt64) (runs : Nat) : IO Unit := do
  for _ in List.range runs do
    let _ ← npUvCtxRunNowait ctx
  return ()

/-- Drain one context's whole event queue as grouped records. -/
def shimEventsOf (ctx : UInt64) : IO (Array (Nat × Nat × Nat)) := do
  let flat ← npUvCtxEvents ctx
  return shimEventTriples flat

/-- Whether a connect completion carrying `token` is present. -/
def shimHasToken (evs : Array (Nat × Nat × Nat)) (token : Nat) : Bool :=
  evs.toList.any fun e =>
    match e with
    | (8, _, t) => t == token
    | _ => false

/-- **D10 at the public controls executable.** Two contexts, one process: separate queues, distinct accepted
connection ids, and a teardown that releases only its own context. -/
def perLoopContext : IO UInt32 := do
  let a ← npUvCtxNew
  let b ← npUvCtxNew
  if a == 0 || b == 0 then
    throw (IO.userError s!"per-loop context: the shim refused a context (a={a}, b={b})")
  let aPort ← npUvCtxStart a 0
  let bPort ← npUvCtxStart b 0
  if aPort == 0 || bPort == 0 then
    throw (IO.userError s!"per-loop context: a loopback listener did not bind (a={aPort}, b={bPort})")
  let aTok : UInt32 := 0x0A01
  let bTok : UInt32 := 0x0B01
  let qa ← npUvCtxConnect a 0x7F000001 aPort aTok 0
  let qb ← npUvCtxConnect b 0x7F000001 bPort bTok 0
  if qa != 1 || qb != 1 then
    throw (IO.userError s!"per-loop context: a connect was not queued (a={qa}, b={qb})")
  -- Both loops run before either queue is drained. If the contexts shared one event queue, the first read
  -- below would carry both contexts' records; each queue must instead hold only its own accept and token.
  runShimContext a 64
  runShimContext b 64
  let aEvs ← shimEventsOf a
  let bEvs ← shimEventsOf b
  let aAccepts := shimAcceptIds aEvs
  let bAccepts := shimAcceptIds bEvs
  let aConnect? := shimConnFor aEvs 8 aTok.toNat
  let bConnect? := shimConnFor bEvs 8 bTok.toNat
  let aOwnToken := shimHasToken aEvs aTok.toNat
  let bOwnToken := shimHasToken bEvs bTok.toNat
  let aForeignToken := shimHasToken aEvs bTok.toNat
  let bForeignToken := shimHasToken bEvs aTok.toNat
  let isolated :=
    aEvs.size > 0 && bEvs.size > 0 &&
      aAccepts.length == 1 && bAccepts.length == 1 &&
      aOwnToken && bOwnToken && !aForeignToken && !bForeignToken &&
      aConnect?.isSome && bConnect?.isSome
  IO.println s!"perLoopContext|phase=queues|aEvents={aEvs.size}|bEvents={bEvs.size}|aAccepts={aAccepts.length}|bAccepts={bAccepts.length}|aOwnToken={aOwnToken}|bOwnToken={bOwnToken}|aForeignToken={aForeignToken}|bForeignToken={bForeignToken}|isolated={isolated}"
  unless isolated do
    throw (IO.userError s!"per-loop context: the two contexts did not each own their queued events (aEvents={aEvs.size}, bEvents={bEvs.size}, aAccepts={aAccepts.length}, bAccepts={bAccepts.length}, aForeignToken={aForeignToken}, bForeignToken={bForeignToken})")
  let some aAccept := aAccepts.head?
    | throw (IO.userError s!"per-loop context: context A reported no accepted connection (events={aEvs.size})")
  let some aConnect := aConnect?
    | throw (IO.userError s!"per-loop context: context A reported no connect completion (events={aEvs.size})")
  let some bAccept := bAccepts.head?
    | throw (IO.userError s!"per-loop context: context B reported no accepted connection (events={bEvs.size})")
  let some bConnect := bConnect?
    | throw (IO.userError s!"per-loop context: context B reported no connect completion (events={bEvs.size})")
  let distinct := aAccept != bAccept && aConnect != bConnect
  IO.println s!"perLoopContext|phase=contextA|listener={aPort}|accept={aAccept}|connect={aConnect}|token={aTok}"
  IO.println s!"perLoopContext|phase=contextB|listener={bPort}|accept={bAccept}|connect={bConnect}|token={bTok}"
  IO.println s!"perLoopContext|phase=distinct|aAccept={aAccept}|bAccept={bAccept}|aConnect={aConnect}|bConnect={bConnect}|distinct={distinct}"
  unless distinct do
    throw (IO.userError s!"per-loop context: the two contexts reported colliding connection ids (aConnect={aConnect}, aAccept={aAccept}, bConnect={bConnect}, bAccept={bAccept})")
  let freedA ← npUvCtxFree a
  let bTok2 : UInt32 := 0x0B02
  let qb2 ← npUvCtxConnect b 0x7F000001 bPort bTok2 0
  if qb2 != 1 then
    throw (IO.userError s!"per-loop context: context B refused a connect after context A was freed (queued={qb2})")
  runShimContext b 64
  let bEvs2 ← shimEventsOf b
  let bAccepts2 := shimAcceptIds bEvs2
  let bSecond? := bAccepts2.head?
  let bSecondConnect? := shimConnFor bEvs2 8 bTok2.toNat
  let bOwnToken2 := shimHasToken bEvs2 bTok2.toNat
  let bNoA := !shimHasToken bEvs2 aTok.toNat
  let bFreshAccept := match bSecond? with
    | some id => id != bAccept && id != aAccept
    | none => false
  let bFreshConnect := match bSecondConnect? with
    | some id => id != bConnect
    | none => false
  let bUsable := bAccepts2.length == 1 && bOwnToken2 && bNoA && bFreshAccept && bFreshConnect
  IO.println s!"perLoopContext|phase=teardown|freedA={freedA}|bSecondEvents={bEvs2.size}|bSecondAccepts={bAccepts2.length}|bSecondAccept={bSecond?.getD 0}|bSecondOwnToken={bOwnToken2}|bUsable={bUsable}"
  unless freedA == 1 do
    throw (IO.userError s!"per-loop context: freeing context A did not release it (result={freedA})")
  unless bUsable do
    throw (IO.userError s!"per-loop context: after freeing context A, context B did not work with a fresh connection id (bSecondEvents={bEvs2.size}, bAccepts={bAccepts2.length}, bAccept={bAccept}, aAccept={aAccept})")
  let some bSecond := bSecond?
    | throw (IO.userError s!"per-loop context: context B reported no accepted connection after context A was freed (events={bEvs2.size})")
  let some bSecondConnect := bSecondConnect?
    | throw (IO.userError s!"per-loop context: context B reported no second connect completion (events={bEvs2.size})")
  let freedB ← npUvCtxFree b
  unless freedB == 1 do
    throw (IO.userError s!"per-loop context: freeing context B did not release it (result={freedB})")
  IO.println s!"perLoopContext|phase=done|aAccept={aAccept}|bAccept={bAccept}|aConnect={aConnect}|bConnect={bConnect}|distinct={distinct}|aEvents={aEvs.size}|bEvents={bEvs.size}|aAccepts={aAccepts.length}|bAccepts={bAccepts.length}|aForeignToken={aForeignToken}|bForeignToken={bForeignToken}|isolated={isolated}|freedA={freedA}|bSecondAccept={bSecond}|bSecondConnect={bSecondConnect}|bUsable={bUsable}|ok=true"
  return 0

/-- **The error channel, isolated.**

Two connects and nothing else: one to a port nothing listens on, which must return the failure *as a value*, and
one to a listener this program holds, which must return `ok` — the affirmative control for the first, in the same
run. The successful connection is closed again with `Io.closeWait` before the run returns, so the diagnostic
leaves no socket open past its own record. The failure text is printed rather than classified, because the point
of this mode is to be read.

**The listener is held in a reference that the later read uses.** In the `Std.Async` version of this mode a
socket's descriptor died with the last use of the Lean object that owned it, so a listener collected between the
address read and the connect reset the connection; keeping it in a reference whose last use is after the connect
avoided that. `Runtime.Io` owns the listener and the connections in its shim and closes a connection explicitly,
so the hazard is not the same, but the reference stays: the address is read from the same handle the connect
uses, and the record reads it again afterwards.

Diagnostic: `lake exe controls --runtime-connect`. -/
def runtimeConnect : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let refusedProg : LeanIn.Task.EAsync IO.Error Unit := do
    let _ ← Runtime.Io.connect (Runtime.loopback 1)
    pure ()
  let refused ← Runtime.run e refusedProg
  let refusedStr := match refused with | .ok _ => "ok" | .error err => s!"error:{err}"
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let keep ← IO.mkRef l
  let acceptedProg : LeanIn.Task.EAsync IO.Error Unit := do
    let a ← monadLift (Runtime.Listener.sockName (← keep.get) : IO Std.Net.SocketAddress)
    let c ← Runtime.Io.connect a
    Runtime.Io.closeWait c
  let accepted ← Runtime.run e acceptedProg
  let stillBound ← Runtime.Listener.sockName (← keep.get)
  let acceptedStr := match accepted with | .ok _ => "ok" | .error err => s!"error:{err}"
  IO.println s!"connect|refused={refusedStr}|accepted={acceptedStr}|listener={stillBound}"
  return 0

/- **The cancellation: does a disconnect stop the work, and is a cancelled registration retired?**

SC11 drives this. One process, three actors on one executor: a **work** computation that counts and then parks on
a leaf; the **watcher**, which is the run's own computation — it accepts the first connection, awaits the peer
leaving, and in that same step reads the counter and cancels the work; and a **second connection**, served after
the cancellation and echoed.

The assertion is `counterAtCancel = counterFinal`: no step of a cancelled computation runs after the cancellation
was requested. It is the abort law rather than a timing claim — the counter is read in the cancelling step and
again after the run returns, so no clock enters it, and the leaf is resolved *after* the cancellation, so the
resumed step is one that would otherwise run.

`pendingAtCancel` and `pendingAfterCancel` are the registry's half. The work is parked when the cancellation
arrives, so a registration of its own is outstanding; once the computation it belongs to is gone it must not go on
being counted as work in flight. The second leaf is what makes that visible: it never completes, so a step of the
cancelled computation that ran would leave a registration behind for good.

`runUs` is printed and never asserted: the drain's latency is the poll interval, which is W7's absence rather than
a property of cancellation. -/
def runtimeCancel : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let counter ← IO.mkRef (0 : Nat)
  -- The leaf the work parks on, resolved by the watcher *after* it cancels.
  let gate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  -- The leaf that never completes: the work reaches it only if a cancelled step ran, so its registration is what
  -- makes "not counted as in flight" observable rather than assumed.
  let dead ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let workRes ← IO.mkRef (none : Option (Except IO.Error Unit))
  let workTok ← IO.mkRef (none : Option LeanIn.Task.Cancel)
  let pendingAfterRef ← IO.mkRef (0 : Nat)
  let disconnectRef ← IO.mkRef "no"
  let secondRef ← IO.mkRef "no"
  let atCancelRef ← IO.mkRef (0 : Nat)
  let pendingAtRef ← IO.mkRef (0 : Nat)
  let doubleRef ← IO.mkRef "no"
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let keep ← IO.mkRef l
  let addrRef ← IO.mkRef (none : Option Std.Net.SocketAddress)
  -- The new operation, measured: the fields are the plan's (`§5`), and every figure comes from a loop of its own
  -- inside one run, so nothing about the machine's state between runs enters them.
  --
  --   hooksAwaits / hooksCancelled  the registry's *live* registrations with N awaits in flight, and after those N
  --                                 are cancelled; registrySize is the same registry by list length, which the
  --                                 entries of a cancelled computation no longer appear in at all
  --   nsAwait                       spawn and await, without a cancellation
  --   nsCancel, and its three parts  the token set, the `resolveFirst`, and the retire, each measured alone
  --
  -- Two corrections are baked in, both found by measurement rather than by reading. A bare statement of a
  -- computation in this monad is not run, so the parkers get an explicit await before they are counted. And the
  -- promise they await is held by a reference this function reads *after* the run: a `Promise` whose last reference
  -- is dropped makes its task finish with `none`, so the first version of this bench was cancelling two hundred
  -- computations that had already completed, and counting a registry of dead entries as though it were in flight.
  -- That is the same lifetime rule SC9 and SC10 found for sockets, here for a promise.
  let benchN := 200
  let benchE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let benchHooks ← Runtime.Hooks.new
  let never ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let hold ← IO.mkRef (some never)
  let benchProg : LeanIn.Task.EAsync IO.Error String := do
    let clock : IO Nat := IO.monoNanosNow
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let t0 ← monadLift clock
    for _ in List.range benchN do
      let h ← LeanIn.Task.MonadAsync.spawn (pure ())
      let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
      pure ()
    let t1 ← monadLift clock
    -- The loop cancels a computation that will never finish on its own, so the cancellation's `resolveFirst` is
    -- that cell's only writer. Cancelling one that *can* finish would make production without the gate — the state
    -- this mode must still be able to run, because the scenario's red lives there — resolve the same cell twice,
    -- which `Join.resolve` is loud about. Awaiting the handle here would be worse still: it would make the whole
    -- mode depend on the gate being present, which is what a red must not do.
    for _ in List.range benchN do
      let h ← LeanIn.Task.MonadAsync.spawn (LeanIn.Task.EAsync.ofAsync (Runtime.Time.never : LeanIn.Task.Async Unit))
      monadLift (Runtime.Leaf.cancel benchHooks h push (.error (.userError "bench")) : IO Unit)
      pure ()
    let t2 ← monadLift clock
    let ran ← monadLift (IO.mkRef (0 : Nat) : BaseIO (IO.Ref Nat))
    let parkers ← (List.range benchN).mapM (fun _ =>
      LeanIn.Task.MonadAsync.spawn (do
        monadLift (ran.modify (· + 1) : BaseIO Unit)
        Runtime.Leaf.awaitPromiseE benchHooks never))
    let _ ← LeanIn.Task.EAsync.ofAsync (Runtime.Time.sleep (Runtime.Clock.live benchHooks) 20)
    let awaits ← monadLift (Runtime.pending benchHooks : IO Nat)
    let size ← monadLift (Runtime.Hooks.size benchHooks : IO Nat)
    let ranN ← monadLift (ran.get : IO Nat)
    -- These loops time isolated operations, not a full cancellation decomposition: one token is set repeatedly
    -- (only its first set changes it), and one cell is resolved repeatedly (only its first resolution wins).
    -- The parkers' tokens remain unset, so each retire scan retains the N registry entries rather than modelling
    -- cancellation-shaped removal.
    let one ← LeanIn.Task.MonadAsync.spawn (pure ())
    let t3 ← monadLift clock
    for _ in List.range benchN do monadLift (one.token.set : BaseIO Unit)
    let t4 ← monadLift clock
    let cell ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    for _ in List.range benchN do monadLift (LeanIn.Task.Join.resolveFirst cell push () : IO Unit)
    let t5 ← monadLift clock
    for _ in List.range benchN do monadLift (Runtime.Hooks.retire benchHooks : IO Unit)
    let t6 ← monadLift clock
    for h in parkers do
      let push2 ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
      monadLift (Runtime.Leaf.cancel benchHooks h push2 (.error (.userError "bench")) : IO Unit)
    let cancelled ← monadLift (Runtime.pending benchHooks : IO Nat)
    return s!"hooksAwaits={awaits}|hooksCancelled={cancelled}|registrySize={size}|nsAwait={(t1 - t0) / benchN}|nsCancel={(t2 - t1) / benchN}|nsCancelFlag={(t4 - t3) / benchN}|nsCancelResolve={(t5 - t4) / benchN}|nsCancelRetire={(t6 - t5) / benchN}|parkersRan={ranN}"
  let benchOut ← Runtime.run benchE benchProg
  let benchStr := match benchOut with
    | .ok s => s
    | .error _ => "failed"
  -- A use after the run, so the promise outlives the parkers that await it.
  let _held ← hold.get
  IO.println s!"cancelbench|{benchStr}"
  let runAt ← IO.mkRef (0 : Nat)
  runAt.set (← IO.monoNanosNow)
  let payload : ByteArray := "cancel me".toUTF8
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let a ← monadLift (Runtime.Listener.sockName (← keep.get) : IO Std.Net.SocketAddress)
    addrRef.set (some a)
    let work : LeanIn.Task.EAsync IO.Error Unit := do
      counter.modify (· + 1)
      let _ ← Runtime.Leaf.awaitPromiseE hooks gate
      counter.modify (· + 1)
      let _ ← Runtime.Leaf.awaitPromiseE hooks dead
      pure ()
    let handle ← LeanIn.Task.MonadAsync.spawn work
    workTok.set (some handle.token)
    let c1 ← Runtime.Listener.accept (← keep.get) hooks
    -- The first connection is served by watching its read side: the peer closing *is* the disconnect, and no
    -- clock is involved. The work was spawned before this step, so it is parked by the time the peer leaves.
    let arrived ← Runtime.Conn.recv c1 hooks
    disconnectRef.set (if arrived == none then "yes" else "no")
    let atCancel ← counter.get
    let tok ← workTok.get
    let ofWork (k : LeanIn.Task.Cancel) : LeanIn.Task.EAsync IO.Error Nat :=
      monadLift (Runtime.pendingFor hooks k : IO Nat)
    let pendingAt ← match tok with
      | some tk => ofWork tk
      | none    => pure 0
    atCancelRef.set atCancel
    pendingAtRef.set pendingAt
    -- The cancellation's route is read here, in the step that makes the call: a route fetched earlier would
    -- be the route of a worker this step may not be running on.
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    monadLift (Runtime.Leaf.cancel hooks handle push (.error (.userError "canceled")) : IO Unit)
    let afterCancel ← match tok with
      | some tk => ofWork tk
      | none    => pure 0
    pendingAfterRef.set afterCancel
    let ok : Except IO.Error Unit := .ok ()
    monadLift (IO.Promise.resolve ok gate : BaseIO Unit)
    let secondTry ← try
        let push2 ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
        monadLift (Runtime.Leaf.cancel hooks handle push2 (.error (.userError "canceled")) : IO Unit)
        pure "ok"
      catch _ => pure "raised"
    doubleRef.set secondTry
    -- The second connection: accepted and echoed after the cancellation, which is W5's second clause.
    let c2 ← Runtime.Listener.accept (← keep.get) hooks
    match ← Runtime.Conn.recv c2 hooks with
    | some bs =>
      Runtime.Conn.send c2 hooks bs
      -- The payload is compared rather than assumed: "served" here means the echo came back, not only that the
      -- connection was accepted.
      secondRef.set (if bs == payload then "yes" else "no")
    | none => secondRef.set "no"
    let res ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await handle)
    workRes.set (some res)
    pure ()
  let server ← IO.asTask (Runtime.run e program) _root_.Task.Priority.dedicated
  let addr ← do
    let mut a : Option Std.Net.SocketAddress := none
    while a.isNone do a ← addrRef.get
    pure (a.getD (Runtime.loopback 0))
  let echoed ← Std.Async.Async.block do
    let c ← Std.Async.TCP.Socket.Client.mk
    c.connect addr
    c.shutdown
    let c2 ← Std.Async.TCP.Socket.Client.mk
    c2.connect addr
    c2.send payload
    let got ← c2.recv? 65536
    c2.shutdown
    return got
  let outcome ← IO.wait server
  let returnedAt ← IO.monoNanosNow
  let counterFinal ← counter.get
  let _stillBound ← Runtime.Listener.sockName (← keep.get)
  let cancelledStr :=
    match ← workRes.get with
    | some (.error _) => "canceled"
    | some (.ok _)    => "ok"
    | none            => "none"
  let _echoed ← IO.mkRef echoed
  match outcome with
  | .error err        => IO.println s!"cancel|failed={err}"; return 1
  | .ok (.error err)  => IO.println s!"cancel|failed={err}"; return 1
  | .ok (.ok ()) =>
    IO.println s!"cancel|disconnect={← disconnectRef.get}|second={← secondRef.get}|counterAtCancel={← atCancelRef.get}|counterFinal={counterFinal}|pendingAtCancel={← pendingAtRef.get}|pendingAfterCancel={← pendingAfterRef.get}|cancelled={cancelledStr}|doubleCancel={← doubleRef.get}|runUs={(returnedAt - (← runAt.get)) / 1000}"
    return 0

/-- **D1 — a cancelled resolution releases its parked registration, and a queued lookup never starts.**

Two runs on the single-carrier driver, with the same detector for each. The detector is the shim's monotone
count of `uv_getaddrinfo` invocations (`resolveStats.started`), read as a delta around a run; a registration
acknowledgement (`resolveCheckedOnRegistered`) marks the point after the native submission is queued and before
the operation parks.

* The **affirmative control** submits a numeric-only lookup (`127.0.0.1`, which `getaddrinfo` parses locally),
  observes its parked registration, lets the driver apply it, and the started delta must be 1. That shows the
  detector does see a lookup that runs.
* The **cancelled case** submits the same numeric-only lookup, waits for the registration acknowledgement, and
  cancels the owning computation from a step that runs before the driver returns to the loop — so the
  submission is still queued. It then runs an explicit loop pass, and only after that reads the counts: the
  started delta must stay 0, the parked registration must be gone, the native count must be 0, the shim's one
  late counter must not move, and the withdrawal's own counts must show the submission removed from the queue.
  `parkedAtOuterResolve` is sampled in `Runtime.Leaf.cancel`'s pre-settlement phase, after the loop withdrawal;
  finalizer cleanup and terminal publication may still delay cell resolution. This mode registers no finalizers,
  so that sample must be 0, while `parkedAtRegister=1` in the same record affirms the detector.

The **executing-lookup** case is not asserted. Once the loop has applied the submission, the lookup has been
handed to libuv's threadpool and can complete inside the same loop iteration; `native = 1` is therefore not
deterministic without a clock or a network hold, which this control does not use. The `started` delta is what
separates "the queued cancellation prevented the lookup" from "it ran and completed before the reading".

Diagnostic: `lake exe controls --runtime-resolve-cancel`. -/
def runtimeResolveCancel : IO UInt32 := do
  let numeric := "127.0.0.1"
  let failureText : Runtime.Io.ResolveFailure → String
    | .failed m => "failed:" ++ m
    | .local m  => "local:" ++ m
  -- The affirmative control: a lookup the detector must see start.
  let e₁ ← Sched.Executor.new LeanIn.Task.Item 256 1
  let atRegister ← IO.mkRef (0 : Nat)
  let parkedAtRegister ← IO.mkRef (0 : Nat)
  let beforeControl ← Runtime.Io.resolveStats
  let controlProg : LeanIn.Task.EAsync Runtime.Io.ResolveFailure Unit := do
    let _ ← Runtime.Io.resolveCheckedOnRegistered numeric 80 (do
      atRegister.set (← Runtime.Io.resolveStats).started
      parkedAtRegister.set (← Runtime.Io.parkedResolves))
    pure ()
  let control ← Runtime.run e₁ controlProg
  let afterControl ← Runtime.Io.resolveStats
  let controlStarted := afterControl.started - beforeControl.started
  let atRegisterDelta := (← atRegister.get) - beforeControl.started
  match control with
  | .error e =>
    IO.println s!"resolveCancel|control|failed={failureText e}"
    return 1
  | .ok () => pure ()
  -- The cancelled case: the same lookup, withdrawn before the loop applies its submission.
  let e₂ ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let gate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gateTok ← LeanIn.Task.Cancel.new
  let gateTask : LeanIn.Task.Task Unit := ⟨gate, gateTok⟩
  let parkedSeen ← IO.mkRef (0 : Nat)
  let startedAtRegister ← IO.mkRef (0 : Nat)
  let parkedAfterPass ← IO.mkRef (0 : Nat)
  let startedAfterPass ← IO.mkRef (0 : Nat)
  let nativeAfterPass ← IO.mkRef (0 : Nat)
  let lateAfterPass ← IO.mkRef (0 : Nat)
  let beforeCancel ← Runtime.Io.resolveStats
  let cancelProg : LeanIn.Task.EAsync Runtime.Io.ResolveFailure Unit := do
    let h ← LeanIn.Task.MonadAsync.spawn
      (Runtime.Io.resolveCheckedOnRegistered numeric 80 (do
        parkedSeen.set (← Runtime.Io.parkedResolves)
        startedAtRegister.set (← Runtime.Io.resolveStats).started
        LeanIn.Task.Join.resolveFirst gate (Runtime.sharedPush e₂) ()))
    -- The acknowledgement is resolved from inside the resolving step, so this waits on the registration and
    -- runs while the driver still has work: it never returns to the loop before the cancellation below.
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await gateTask)
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO
      (Runtime.Leaf.cancel hooks h push
        (.error (.local "the resolve-cancel control cancelled this resolution"))))
    -- The explicit post-cancel loop pass. If the queued submission had survived the withdrawal, this is where
    -- the loop would apply it and call `uv_getaddrinfo`; the readings are taken after it, not before.
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO Runtime.npUvRunNowait)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO do
      let s ← Runtime.Io.resolveStats
      parkedAfterPass.set s.parked
      startedAfterPass.set s.started
      nativeAfterPass.set s.native
      lateAfterPass.set s.late)
    pure ()
  let canceled ← Runtime.run e₂ cancelProg
  let afterCancel ← Runtime.Io.resolveStats
  let outerResolveParked := afterCancel.parkedAtOuterResolve
  let startedAfter := ← startedAfterPass.get
  let nativeAfter := ← nativeAfterPass.get
  let lateAfter := ← lateAfterPass.get
  let canceledStarted := startedAfter - beforeCancel.started
  let startedAtRegisterDelta := (← startedAtRegister.get) - beforeCancel.started
  let lateDelta := lateAfter - beforeCancel.late
  let withdrawn := afterCancel.withdrawn - beforeCancel.withdrawn
  let queuedRemoved := afterCancel.queuedRemoved - beforeCancel.queuedRemoved
  let parkedAtHook := ← parkedSeen.get
  let parkedAfter := ← parkedAfterPass.get
  match canceled with
  | .error e =>
    IO.println s!"resolveCancel|canceled|failed={failureText e}"
    return 1
  | .ok () => pure ()
  IO.println s!"resolveCancel|control|parkedAtRegister={← parkedAtRegister.get}|startedAtRegisterDelta={atRegisterDelta}|startedDelta={controlStarted}|nativeAfter={afterControl.native}"
  IO.println s!"resolveCancel|canceled|parkedAtRegister={parkedAtHook}|parkedAtOuterResolve={outerResolveParked}|startedAtRegisterDelta={startedAtRegisterDelta}|parkedAfterPass={parkedAfter}|startedDelta={canceledStarted}|nativeAfterPass={nativeAfter}|lateDelta={lateDelta}|withdrawn={withdrawn}|queuedRemoved={queuedRemoved}"
  let controlOk := controlStarted == 1 && (← parkedAtRegister.get) == 1 && atRegisterDelta == 0 &&
    afterControl.native == 0
  let canceledOk := canceledStarted == 0 && parkedAtHook == 1 && parkedAfter == 0 &&
    nativeAfter == 0 && withdrawn == 1 && queuedRemoved == 1 && lateDelta == 0 &&
    outerResolveParked == 0
  unless controlOk do
    throw (IO.userError "resolve-cancel control: the affirmative lookup did not start exactly once")
  unless canceledOk do
    throw (IO.userError "resolve-cancel control: the cancelled queued lookup was not fully withdrawn")
  return 0

/- **The drain: does a stop, with a connection in flight, return the loop's own value?**

It began as the first rung of a ladder — the loop with no connections at all, so that `tryAccept` returns `none`,
the poll sleeps, and the stop flag is the only thing that can end it. That rung found a real bug: the run came
back as `error: Runtime.run: the driver stopped before the computation finished`, because `blockOn` ended the
driver as soon as the pool was empty and the executor was stopping, and a stopped executor still holds work as
continuations registered on leaves — those are not in the pool by construction, because an awaited leaf yields
and queues nothing. Fixed in `blockOn`, it now reads the server-shaped half too: the served connection stops the
executor from *inside* the body, so a connection is in flight when the stop arrives by construction rather than by
a race with the accept, and the record reads `served=1 echoed=yes inFlightAfter=0 pendingHooks=0` — the
connection's own echo coming back after the stop, an empty pool, and no leaf registration left outstanding.

`drainUs` is recorded and never asserted on: the poll interval bounds the drain, and that interval is W7's
absence showing through rather than a property of this mode. A diagnostic, not a scenario — SC10 is the scenario,
and this mode is the reading its control is built on. -/
def runtimeDrain : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let keep ← IO.mkRef l
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let served ← IO.mkRef (0 : Nat)
  let addrRef ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let stopAt ← IO.mkRef (0 : Nat)
  let server ← IO.asTask (Runtime.run e (do
    let a ← monadLift (Runtime.Listener.sockName (← keep.get) : IO Std.Net.SocketAddress)
    addrRef.set (some a)
    Runtime.serveUntilStopped hooks e (← keep.get) 1 (fun c => do
      served.modify (· + 1)
      -- The connection stops the server, and it does so *here*, inside the body being served. That removes the
      -- race the first version had: a client that sends and then stops can stop before the accept happens, and
      -- then the loop drains an empty list while the connection waits in the backlog for an accept that never
      -- comes — a hang, produced twice. Stopping from inside the served connection makes "a connection is in
      -- flight when the stop arrives" true by construction rather than by hope.
      let now ← monadLift (IO.monoNanosNow : IO Nat)
      stopAt.set now
      monadLift (e.stop : IO Unit)
      echoAccepted hooks c) [])) _root_.Task.Priority.dedicated
  let payload : ByteArray := "drain me".toUTF8
  let addr ← do
    let mut a : Option Std.Net.SocketAddress := none
    while a.isNone do a ← addrRef.get
    pure (a.getD (Runtime.loopback 0))
  let echoed ← Std.Async.Async.block do
    let c ← Std.Async.TCP.Socket.Client.mk
    c.connect addr
    c.send payload
    let got ← c.recv? 65536
    c.shutdown
    return got
  let outcome ← IO.wait server
  -- A use *after* the drain, so the listener outlives the loop that used it. This is the rule `--runtime-connect`
  -- found: a socket's descriptor dies with the last use of the Lean object owning it, and the loop's final
  -- `tryAccept` is not the end of the run — the drain waits on connections after it, and the reset that produced
  -- the first version of this mode was that socket going away mid-drain.
  let stillBound ← Runtime.Listener.sockName (← keep.get)
  let returnedAt ← IO.monoNanosNow
  let (inFlightAfter, _) ← e.observe
  let pendingAfter ← Runtime.pending hooks
  let echoedStr := if echoed == some payload then "yes" else "no"
  let servedStr := toString (← served.get)
  match outcome with
  | .error err => IO.println s!"drain|failed={err}"; return 1
  | .ok (.error err) => IO.println s!"drain|failed={err}"; return 1
  | .ok (.ok ()) =>
    IO.println s!"drain|served={servedStr}|echoed={echoedStr}|inFlightAfter={inFlightAfter}|pendingHooks={pendingAfter}|listener={stillBound}|drainUs={(returnedAt - (← stopAt.get)) / 1000}"
    return 0

/-- **SC12 — blocking jobs run off the carrier, on a bounded pool, without stalling the executor.**

Four blocking jobs go through the runtime's blocking pool, each recording the thread it ran on, while a
heartbeat of cheap carrier steps keeps the executor busy and reads the runtime's outstanding-registration
count. One record reads: the jobs ran on threads other than `carrier` (2), four jobs shared at most
`poolWorkers` threads, so it is a pool and not a thread per job (3), a carrier step fell strictly between the
first job's start and its completion (4), every completion resumed on the carrier (5), the stock-priority task
finished before the jobs did (6), the accounting reader saw every job while they were outstanding (7) and none
after the pool was shut down (8), and every worker exited (9). Every identity is `IO.getTID` read where it
happened and every order is the actors' own annotation order; `runUs` is printed and never asserted on.

The mode also prints the readings of its own detectors on a `blockctl|` line: the distinct-thread detector
counts two on two distinct tids and one on a repeat, the order detector rejects the blocking-shaped order and
accepts an interleaved one, and the stock guard rejects a record that says the stock pool was taken.

Diagnostic: `lake exe controls --runtime-blocking`. -/
def runtimeBlocking : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let pool ← Runtime.BlockingPool.new 2
  let carrier ← IO.getTID
  let jobs := 4
  let log ← IO.mkRef ([] : List String)
  let jobTids ← IO.mkRef ([] : List UInt64)
  let resumeTids ← IO.mkRef ([] : List UInt64)
  let pendingPeak ← IO.mkRef (0 : Nat)
  -- Every actor records where it ran and what it did, at the point it happened. Each job writes its own
  -- thread into its own cell, so the identities are collected in job order rather than in completion order.
  let jobBody (i : Nat) (cell : IO.Ref (Option UInt64)) : IO Unit := do
    log.modify (fun l => l ++ [s!"job{i}-start"])
    cell.set (some (← IO.getTID))
    IO.sleep (25 : UInt32)
    log.modify (fun l => l ++ [s!"job{i}-done"])
  -- The heartbeat is *steps*, not one long step: it appends `hb` and reads the registry, then yields to a
  -- trivial child and awaits it, so each iteration is another carrier step.
  let rec heartbeat : Nat → LeanIn.Task.Async Unit
    | 0 => pure ()
    | n + 1 => do
        let p ← monadLift (Runtime.pending hooks)
        monadLift (pendingPeak.modify (fun m => max m p) : IO Unit)
        log.modify (fun l => l ++ ["hb"])
        let h ← LeanIn.Task.Async.spawn (pure () : LeanIn.Task.Async Unit)
        LeanIn.Task.Async.await h
        heartbeat n
  let carrierBetween (events : List String) : Bool :=
    match events.findIdx? (· == "job0-start"), events.findIdx? (· == "job0-done") with
    | some s, some d => (events.drop (s + 1)).take (d - (s + 1)) |>.any (· == "hb")
    | _, _ => false
  let stockGuard : String → Bool := fun v => v == "yes"
  let runAt ← IO.monoNanosNow
  let _ ← Runtime.run e (do
    -- 1. the four blocking jobs
    let hs ← (List.range jobs).mapM (fun i => do
      let cell ← monadLift (IO.mkRef (none : Option UInt64))
      let h ← LeanIn.Task.Async.spawn (Runtime.spawnBlocking pool hooks (jobBody i cell))
      pure (cell, h))
    -- 2. the heartbeat
    let hb ← LeanIn.Task.Async.spawn (heartbeat 200)
    -- 3. one stock default-priority task, awaited
    let stock ← monadLift (IO.asTask (log.modify (fun l => l ++ ["stock"])) _root_.Task.Priority.default)
    let _ ← monadLift (IO.wait stock)
    -- 4. await every job, recording the thread its continuation resumed on
    hs.forM (fun (_, h) => do
      LeanIn.Task.Async.await h
      let tid ← monadLift (IO.getTID : IO UInt64)
      monadLift (resumeTids.modify (fun l => l ++ [tid]) : IO Unit))
    -- the job identities, read in job order
    hs.forM (fun (cell, _) => do
      match ← monadLift (cell.get : IO (Option UInt64)) with
      | some t => monadLift (jobTids.modify (fun l => l ++ [t]) : IO Unit)
      | none   => pure ())
    -- 5. the heartbeat, then the pool's own shutdown/drain
    LeanIn.Task.Async.await hb
    monadLift (Runtime.BlockingPool.shutdownAndWait pool)
    pure ())
  let returnedAt ← IO.monoNanosNow
  let events ← log.get
  let tids ← jobTids.get
  let rtids ← resumeTids.get
  let peak ← pendingPeak.get
  let pendingAfter ← Runtime.pending hooks
  let exited ← pool.state.atomically do return (← get).exited
  let lastDone := (events.findIdx? (· == s!"job{jobs - 1}-done")).getD 0
  let stockBefore := decide ((events.findIdx? (· == "stock")).getD events.length < lastDone)
  let during := if carrierBetween events then "yes" else "no"
  let stockBeforeStr := if stockBefore then "yes" else "no"
  let tidsStr := String.intercalate "," (tids.map toString)
  let rtidsStr := String.intercalate "," (rtids.map toString)
  IO.println s!"block|jobs={jobs}|carrier={carrier}|jobTids=[{tidsStr}]|poolWorkers={pool.workers}|carrierDuringFirstJob={during}|resumeTids=[{rtidsStr}]|stockBeforeJobs={stockBeforeStr}|pendingPeak={peak}|pendingAfter={pendingAfter}|workersExited={exited}|runUs={(returnedAt - runAt) / 1000}"
  IO.println s!"blockctl|distinctTwo={(distinctOf [0, 1]).length}|distinctRepeat={(distinctOf [7, 7]).length}|orderBlocking={carrierBetween ["job0-start", "job0-done", "hb"]}|orderInterleaved={carrierBetween ["job0-start", "hb", "job0-done"]}|stockGuardYes={if stockGuard "yes" then "accepted" else "rejected"}|stockGuardNo={if stockGuard "no" then "accepted" else "rejected"}"
  return 0

/- **SC13 — async synchronisation: a mutex, a semaphore and a bounded channel on one carrier.**

Three computations share an async mutex across awaits and their sections do not overlap; an unrelated
step falls strictly inside the first section; a flood of sends against a bounded channel holds with an
exact accepted/rejected count beside a channel with room; a semaphore's permits are counted exactly;
and each primitive's cancellation law is read from a non-parking probe — a cancelled lock waiter is
not granted the lock, a cancelled receiver consumes no message, a cancelled sender consumes no slot.
Every comparison is a named field of the mode's one `sync|` record, and every event in its `order`
field was appended by the actor that caused it, where it happened. Nothing reads a queue or a slot:
the boundary is the executable's stdout. The mode also prints its own checker's readings on a
well-formed record and on near misses (`syncctl|`), and three measurement lines that are printed and never
asserted: `syncbench|`, the per-operation costs, `waiterbench|`, the cost of parking a large number of
waiters on one primitive, and `chanunit|`, the served channel operation decomposed part by part. -/

/-- The `sync|` record's fields, in the order the mode prints them. -/
def syncFields : List String :=
  ["cap", "order", "aResult", "bResult", "sent", "tryAccepted", "tryRejected", "parkedDelivered",
   "controlAccepted", "controlRejected", "semAccepted", "semRejected", "semAfterRelease",
   "cancelLockAcquired", "cancelRecvValue", "cancelSendGhost", "cancelSendAccepted", "runUs"]

/-- One field of a `key=value|…` record: its value when the key appears exactly once and nonempty,
and `none` when it is absent, repeated or empty — so a value is never bound from a neighbour. -/
def syncField (rec key : String) : Option String :=
  let vals := (rec.splitOn "|").filterMap (fun tok =>
    match tok.splitOn "=" with
    | [k, v] => if k == key then some v else none
    | _      => none)
  match vals with
  | [v] => if v == "" then none else some v
  | _   => none

/-- A nonempty natural field. -/
def syncNat (rec key : String) : Option Nat :=
  (syncField rec key).bind String.toNat?

/-- The record's fields are exactly `syncFields`, in order, each nonempty. -/
def syncShaped (rec : String) : Bool :=
  let toks := rec.splitOn "|"
  toks.length == syncFields.length &&
  (toks.zip syncFields).all (fun (tok, key) =>
    match tok.splitOn "=" with
    | [k, v] => k == key && v != ""
    | _      => false)

/-- The `order` stream: exactly the six events `a-enter`, `a-exit`, `b-enter`, `b-exit`, `u`, `u`,
once each; the two sections do not interleave; and a `u` falls strictly inside the first section. The
relations are read from the events' positions, never from a stream compared to a fixed string. -/
def syncOrderOk (events : List String) : Bool :=
  events.length == 6 &&
  events.count "u" == 2 && events.count "a-enter" == 1 && events.count "a-exit" == 1 &&
  events.count "b-enter" == 1 && events.count "b-exit" == 1 &&
  events.all (fun e => e == "u" || e == "a-enter" || e == "a-exit" || e == "b-enter" || e == "b-exit") &&
  (match events.findIdx? (· == "a-enter"), events.findIdx? (· == "a-exit"),
         events.findIdx? (· == "b-enter"), events.findIdx? (· == "b-exit") with
   | some ai, some ax, some bi, some bx =>
       ai < ax && bi < bx && (ax < bi || bx < ai) &&
       (let first := if ai < bi then (ai, ax) else (bi, bx)
        ((List.range events.length).filter (fun i => events.getD i "" == "u")).any
          (fun i => first.1 < i && i < first.2))
   | _, _, _, _ => false)

/-- The record satisfies every binding of the contract: both holders' values are distinct and
present, the bound holds exactly with its affirmative control, every parked send is delivered, the
semaphore's count is exact, and the three cancellation probes read the expected fields. -/
def syncOk (rec : String) : Bool :=
  syncShaped rec &&
  (match syncField rec "order" with
   | some o => syncOrderOk (o.splitOn ",")
   | none   => false) &&
  (match syncField rec "aResult", syncField rec "bResult" with
   | some a, some b => a != b
   | _, _           => false) &&
  (match syncNat rec "cap", syncNat rec "sent", syncNat rec "tryAccepted", syncNat rec "tryRejected",
         syncNat rec "parkedDelivered", syncNat rec "controlAccepted", syncNat rec "controlRejected",
         syncNat rec "semAccepted" with
   | some cap, some sent, some ta, some tr, some pd, some ca, some cr, some sa =>
       sent == cap + 1 && ta == cap && tr == 1 && pd == sent && ca == sent && cr == 0 && sa == 2
   | _, _, _, _, _, _, _, _ => false) &&
  syncField rec "semRejected" == some "no" &&
  syncField rec "semAfterRelease" == some "yes" &&
  syncField rec "cancelLockAcquired" == some "yes" &&
  syncField rec "cancelRecvValue" == some "present" &&
  syncField rec "cancelSendGhost" == some "absent" &&
  syncField rec "cancelSendAccepted" == some "yes"

/-- The checker's verdict as one word, so a reading is `accepted` or `rejected` and nothing else. -/
def syncReading (b : Bool) : String := if b then "accepted" else "rejected"

/-- A well-formed `sync|` record, built from the record syntax and the expected values rather than
from the mode's output, so the checker's controls cannot agree with the mode by construction. -/
def syncGoodRec : String :=
  "cap=2|order=a-enter,u,a-exit,b-enter,u,b-exit|aResult=7|bResult=9|sent=3|tryAccepted=2|tryRejected=1|parkedDelivered=3|controlAccepted=3|controlRejected=0|semAccepted=2|semRejected=no|semAfterRelease=yes|cancelLockAcquired=yes|cancelRecvValue=present|cancelSendGhost=absent|cancelSendAccepted=yes|runUs=0"

def syncNearOrderOverlap : String :=
  syncGoodRec.replace "order=a-enter,u,a-exit,b-enter,u,b-exit" "order=a-enter,b-enter,a-exit,b-exit,u,u"

def syncNearUnrelated : String :=
  syncGoodRec.replace "order=a-enter,u,a-exit,b-enter,u,b-exit" "order=a-enter,a-exit,u,u,b-enter,b-exit"

def syncNearCount : String := syncGoodRec.replace "tryAccepted=2" "tryAccepted=1"
def syncNearControl : String := syncGoodRec.replace "controlRejected=0" "controlRejected=1"
def syncNearSemCount : String := syncGoodRec.replace "semAccepted=2" "semAccepted=1"
def syncNearSemAfter : String := syncGoodRec.replace "semAfterRelease=yes" "semAfterRelease=no"
def syncNearLock : String := syncGoodRec.replace "cancelLockAcquired=yes" "cancelLockAcquired=no"
def syncNearRecv : String := syncGoodRec.replace "cancelRecvValue=present" "cancelRecvValue=lost"
def syncNearSend : String := syncGoodRec.replace "cancelSendGhost=absent" "cancelSendGhost=present"

def syncCtlPair (name near : String) : String :=
  s!"{name}Near={syncReading (syncOk near)}|{name}Good={syncReading (syncOk syncGoodRec)}"

/-- The mode's own checker readings, on a record whose named relation is broken and on a well-formed
record: each pair is `rejected` then `accepted` when the checker discriminates. -/
def syncCtlLine : String :=
  "syncctl|" ++ String.intercalate "|" [
    syncCtlPair "orderOverlap" syncNearOrderOverlap,
    syncCtlPair "unrelatedInside" syncNearUnrelated,
    syncCtlPair "countExact" syncNearCount,
    syncCtlPair "controlShows" syncNearControl,
    syncCtlPair "semCount" syncNearSemCount,
    syncCtlPair "semAfter" syncNearSemAfter,
    syncCtlPair "lockProbe" syncNearLock,
    syncCtlPair "recvProbe" syncNearRecv,
    syncCtlPair "sendProbe" syncNearSend]

/-- `n` lock/unlock pairs on one mutex, as one computation. A release delivers the waiters it wakes, so it
takes the releasing step's own route. -/
def syncLockPairs (m : LeanIn.Task.Sync.Mutex) : Nat → LeanIn.Task.Async Unit
  | 0     => pure ()
  | n + 1 => do
      LeanIn.Task.Sync.Mutex.lock m
      let push ← LeanIn.Task.Async.push
      LeanIn.Task.Sync.Mutex.unlock m push
      syncLockPairs m n

/-- Yield the rest of this computation as a fresh step on the same carrier, so another computation's step can
run at the boundary. The task layer exposes no primitive for this, so it is spelled here as `ctx.resume` of a
continuation: the item goes into this worker's own slot and this worker fires it, so the context it carries is
already the firing one. -/
def syncYield : LeanIn.Task.Async Unit := ⟨fun k ctx => do
  ctx.resume (LeanIn.Task.Item.ofDeferred ctx (k ()))⟩

/-- `n` lock/unlock pairs where each pair **holds the permit across a yield**, so two computations running this
interleave at the mutex: one takes the permit, yields, and the other's non-parking `tryLock` **finds it held** —
which is the observation recorded in `held`, and the difference between real contention and two chains that each
run straight through — before parking via `lock` until the first releases. The acquisition is the probe: a
`tryLock` that succeeds takes the permit exactly as `lock` would, and only a `tryLock` that fails (the permit
gone, i.e. held by the sibling across its yield) records `held` and then parks. This — not two spawned chains
that each run straight through — is the case an async mutex exists for. -/
def syncLockPairsYielding (m : LeanIn.Task.Sync.Mutex) (held : IO.Ref Bool) : Nat → LeanIn.Task.Async Unit
  | 0     => pure ()
  | n + 1 => do
      let got ← LeanIn.Task.Sync.Mutex.tryLock m
      if got then
        pure ()
      else do
        held.set true
        LeanIn.Task.Sync.Mutex.lock m
      syncYield
      let push ← LeanIn.Task.Async.push
      LeanIn.Task.Sync.Mutex.unlock m push
      syncLockPairsYielding m held n

/-- `n` acquires on one semaphore, as one computation. -/
def syncSemAcquires (s : LeanIn.Task.Sync.Semaphore) : Nat → LeanIn.Task.Async Unit
  | 0     => pure ()
  | n + 1 => do
      LeanIn.Task.Sync.Semaphore.acquire s
      syncSemAcquires s n

/-- `n` releases on one semaphore, as one computation. -/
def syncSemReleases (s : LeanIn.Task.Sync.Semaphore) : Nat → LeanIn.Task.Async Unit
  | 0     => pure ()
  | n + 1 => do
      let push ← LeanIn.Task.Async.push
      LeanIn.Task.Sync.Semaphore.release s push
      syncSemReleases s n

/-- The `syncbench|` rows: per-op nanoseconds for the uncontended and contended lock, a release that
wakes `16` parked waiters, the semaphore's acquire and release, and the bounded channel's per-message
cost beside the same message count through the stock channel in one run. Printed, never asserted.

The contended row runs two computations that each hold the permit across a yield, so they genuinely
interleave at the mutex — one parks while the other holds it — rather than each running its whole chain inside
one step. `heldAcrossYield` prints whether that interleaving was **observed**: a non-parking `tryLock` inside
the yielding chains found the permit already held by the sibling while this computation expected to acquire it.
It prints `no` rather than being omitted, so a construction that failed to interleave shows as `no` instead of
going silent. -/
def syncBench : IO String := do
  let n := 2000
  let timeRun (prog : LeanIn.Task.Async Unit) : IO Nat := do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let t0 ← IO.monoNanosNow
    let _ ← Runtime.run e prog
    let t1 ← IO.monoNanosNow
    return t1 - t0
  let m1 ← LeanIn.Task.Sync.Mutex.new
  let lockNs ← timeRun (syncLockPairs m1 n)
  let m2 ← LeanIn.Task.Sync.Mutex.new
  let heldRef ← IO.mkRef false
  let contNs ← timeRun (do
    let h1 ← LeanIn.Task.Async.spawn (syncLockPairsYielding m2 heldRef (n / 2))
    let h2 ← LeanIn.Task.Async.spawn (syncLockPairsYielding m2 heldRef (n / 2))
    let _ ← LeanIn.Task.Async.await h1
    let _ ← LeanIn.Task.Async.await h2)
  let heldAcross ← heldRef.get
  let heldStr := if heldAcross then "yes" else "no"
  let s1 ← LeanIn.Task.Sync.Semaphore.new n
  let semAcqNs ← timeRun (syncSemAcquires s1 n)
  let s2 ← LeanIn.Task.Sync.Semaphore.new n
  let semRelNs ← timeRun (syncSemReleases s2 n)
  let w := 16
  let s3 ← LeanIn.Task.Sync.Semaphore.new 0
  let relNs ← timeRun (do
    let push ← LeanIn.Task.Async.push
    for _ in List.range w do
      let _ ← LeanIn.Task.Async.spawn (LeanIn.Task.Sync.Semaphore.acquire s3)
      pure ()
    LeanIn.Task.Sync.Semaphore.release s3 push)
  let cap := n
  let c1 ← LeanIn.Task.Sync.Channel.new Nat cap
  let chanOursNs ← timeRun (do
    for i in List.range n do
      let _ ← LeanIn.Task.Sync.Channel.send c1 i
      pure ()
    for _ in List.range n do
      let _ ← LeanIn.Task.Sync.Channel.recv c1
      pure ())
  let c2 ← Std.Channel.new (some n)
  let scT0 ← IO.monoNanosNow
  for i in List.range n do
    let _ ← IO.wait (← Std.Channel.send c2 i)
    let _ ← IO.wait (← Std.Channel.recv c2)
  let scT1 ← IO.monoNanosNow
  let ours := max 1 (chanOursNs / n)
  let stdNs := (scT1 - scT0) / n
  return s!"nsLockUncontended={lockNs / n}|nsLockContended={contNs / n}|heldAcrossYield={heldStr}|nsReleaseWakeW={relNs / w}|nsSemAcquire={semAcqNs / n}|nsSemRelease={semRelNs / n}|nsChanOurs={ours}|nsChanStd={stdNs}|chanRatioPct={stdNs * 100 / ours}"

/-- **Park `n` computations on one operation and time the registration path.**

Each child increments a shared counter as its first action and the child that reaches `n` resolves a
promise the parent waits on, so the parent resumes only after the last child's parking step has run to its
end on the single carrier — a child that increments and then parks does both inside one step, so the
`n`th increment is the last park. The window opens before the child spawns, so the spawn-only control
subtracted in `waiterBench` is like-for-like.

The `n` handles are returned so the caller can cancel the parked waiters: cancelling sets each token and
resolves each cell, so a run whose children never get a permit still ends without waking them. Printed,
never asserted. -/
def parkTimed (hooks : Runtime.Hooks) (n : Nat) (park : LeanIn.Task.Async Unit) :
    LeanIn.Task.Async (Nat × List (LeanIn.Task.Task Unit)) := do
  let counter ← IO.mkRef (0 : Nat)
  let p ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let t0 ← IO.monoNanosNow
  let hs ← (List.range n).mapM fun _ => LeanIn.Task.Async.spawn (do
    let c ← counter.get
    counter.set (c + 1)
    if c + 1 == n then p.resolve (Except.ok ())
    park)
  let _ ← Runtime.Leaf.awaitPromiseE hooks p
  let t1 ← IO.monoNanosNow
  return (t1 - t0, hs)

/-- Run `parkTimed` for `n` on one freshly-built executor, cancel the parked waiters so the run can end,
and return the nanoseconds the window took. -/
def parkRun (n : Nat) (park : LeanIn.Task.Async Unit) : IO Nat := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  Runtime.run e (do
    let (ns, hs) ← parkTimed hooks n park
    let push ← LeanIn.Task.Async.push
    for h in hs do Runtime.Leaf.cancel hooks h push ()
    for h in hs do let _ ← LeanIn.Task.Async.await h; pure ()
    pure ns)

/-- **The raw list costs the registration path is built on**, in the same window: building an `n`-element
list by `acc ++ [x]` and by `x :: acc`. The lengths are summed and printed as a checksum so neither build
can be elided. -/
def nativeListNs (n : Nat) : IO (Nat × Nat × Nat) := do
  let t0 ← IO.monoNanosNow
  let app := (List.range n).foldl (fun acc x => acc ++ [x]) []
  let t1 ← IO.monoNanosNow
  let cons := (List.range n).foldl (fun acc x => x :: acc) []
  let t2 ← IO.monoNanosNow
  return (t1 - t0, t2 - t1, app.length + cons.length)

/-- The machine's 1-minute load average, so a reading can be set beside the load it was taken under. -/
def loadAvg : IO String := do
  try
    let s ← IO.FS.readFile "/proc/loadavg"
    return (s.splitOn " ").headD "?"
  catch _ => return "?"

/-- **The push for a call whose waiter list is empty by construction.** The benches below send into a channel
nobody is parked on and receive from one with no parked sender, so no delivery happens and the call has no route
to name: this says that, rather than borrowing a route that would misdescribe the call. It is never called. -/
def noWaiterPush : LeanIn.Task.Item → BaseIO Unit := fun _ => pure ()

/-- **The `waiterbench|` rows: parking a large number of waiters.**

One line per size `n`: the nanoseconds to park `n` computations on the semaphore's `acquire`, on a full
channel's `send` and on an empty channel's `recv`, total and per waiter; the same invocation's spawn-only
control, total and per waiter; the registration left after the control is subtracted, per waiter — the
figure that shows whether the registration path still grows with the list — and the raw `++`/cons list
costs and the load average of the same window. Printed, never asserted (§1: a timing assertion is a flake
with a schedule). -/
def waiterBench : IO Unit := do
  let sizes := [256, 512, 1024, 2048, 4096]
  let load ← loadAvg
  for n in sizes do
    let ctlNs ← parkRun n (pure ())
    let s ← LeanIn.Task.Sync.Semaphore.new 0
    let semNs ← parkRun n (LeanIn.Task.Sync.Semaphore.acquire s)
    let cs ← LeanIn.Task.Sync.Channel.new Unit 1
    let _ ← LeanIn.Task.Sync.Channel.trySend cs () noWaiterPush
    let sendNs ← parkRun n (do let _ ← LeanIn.Task.Sync.Channel.send cs (); pure ())
    let cr ← LeanIn.Task.Sync.Channel.new Unit 1
    let recvNs ← parkRun n (do let _ ← LeanIn.Task.Sync.Channel.recv cr; pure ())
    let (appNs, consNs, chk) ← nativeListNs n
    let perNs (x : Nat) : Nat := x / n
    let regNs (x : Nat) : Nat := (x - ctlNs) / n
    IO.println s!"waiterbench|n={n}|semNs={semNs}|semPerWaiter={perNs semNs}|semRegPerWaiter={regNs semNs}|sendNs={sendNs}|sendPerWaiter={perNs sendNs}|sendRegPerWaiter={regNs sendNs}|recvNs={recvNs}|recvPerWaiter={perNs recvNs}|recvRegPerWaiter={regNs recvNs}|ctlNs={ctlNs}|ctlPerWaiter={perNs ctlNs}|natAppendNs={appNs}|natConsNs={consNs}|natSum={chk}|load={load}"

/-- The machine's 1-minute load average, so a reading carries the load it was taken under (§1). -/
def chanLoadAvg : IO String := do
  try
    let s ← IO.FS.readFile "/proc/loadavg"
    return (s.splitOn " ").headD "?"
  catch _ => return "?"

/-- **One served channel operation, decomposed.** The `syncbench|` channel row prices the whole served
send/receive at a capacity-`n` channel — where, as its own comment records, the queue reaches its bound only
as the last send completes and the send-park path is therefore never taken — and attributes the residual
against `Std.Channel` to "the per-operation step machinery" without pricing any of it. This mode prices the
parts, in one invocation and beside the stock channel measured in that same run, so the parts have the whole
they decompose.

Every figure is nanoseconds per operation over `n = 2000`, printed and never asserted (§1: a timing assertion
is a flake with a schedule):

* `nsWhole` — the `syncbench|` construction itself: `n` sends into a capacity-`n` channel then `n` receives,
  driven through `Runtime.run`. This is the number the row prints, so the parts have something to sum to.
* `nsStd` — the same `n` messages through the stock channel in this same run, so the pair stays intact.
* `nsLoopAsync` — the same program shape with `pure ()` in place of every send and receive: the CPS closure
  chain and the `forIn`/`bind` skeleton of the `Async` path, with no channel in it, per message.
* `nsLoopIo` — the `IO` loop skeleton alone, per message, the baseline the served transaction row is read
  against.
* `nsServedTx` — the served transaction through the public `trySend`/`tryRecv`, which run the *same* critical
  section a served `send`/`recv` step runs (prune, the room check, enqueue/dequeue, the wake and the store),
  with `nsLoopIo` subtracted; the figure to compare against `--runtime-unit`'s bare-plumbing rows.
* `nsEnqueue` — the enqueue or dequeue and the wake, per message (`nsOpEnqueue` per operation): the public
  difference between a roomy channel's `trySend`/`tryRecv`, which run the `then` and add the enqueue or the
  dequeue, and a full capacity-1 channel's `trySend`, which runs the served branch's `else` — the `live`/`prune`
  walk over the two waiter lists, the room check and the state write, enqueuing nothing.
* `nsJoinPark` — `Join.new` then `Join.onReady`, the cell a **parked** waiter registers and parks on. The
  served path never reaches it (the capacity-`n` channel never fills), so its contribution to `nsWhole` is
  zero; the row prices the park path the served row does not take.
* `nsStep` — `Item.ofAction` plus `Item.stamp`, one step as a `Task.Async` operation costs it. The served run
  constructs one root `Item.ofIndexed` for the whole `2n`-operation program, so its contribution to `nsWhole`
  is zero; the row prices one step.
* `nsCtx` — the `Ctx` record's two `BaseIO` closure fields, the `BaseIO` boundary a step carries.
* `nsNative` — a native `Task` spawn+join, this window's calibration (§1).

The channel's waiter lists are empty throughout the served path, so `live`'s `liftM`/`filterM` runs over `[]`
and cannot be priced apart from prune without a non-empty list — which needs the park path. The private
same-state baseline that isolated the walk — `nsOpBare`, with the `nsBareTx`, `nsOpPrune`, `nsPruneWalk` and
`nsPruneEnqueue` readings derived from it — is withdrawn: pricing it took a bare `Std.Mutex.atomically` over
the channel's state, which the opaque `Channel` no longer exposes. That is stated rather than approximated. -/
def chanDecomp : IO String := do
  let n := 2000
  let k := 20000
  -- Best of two, divided by the operation count, so it is nanoseconds per operation, like `--runtime-unit`.
  let bestNs (iters : Nat) (x : IO Unit) : IO Nat := do
    let mut b := 0
    for _ in List.range 2 do
      let t0 ← IO.monoNanosNow
      x
      let t1 ← IO.monoNanosNow
      if b == 0 || t1 - t0 < b then b := t1 - t0
    return b / iters
  -- The whole served operation: the `syncbench|` construction, per message.
  let nsWhole ← bestNs n do
    let c ← LeanIn.Task.Sync.Channel.new Nat n
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let _ ← Runtime.run e (do
      for i in List.range n do
        let _ ← LeanIn.Task.Sync.Channel.send c i
        pure ()
      for _ in List.range n do
        let _ ← LeanIn.Task.Sync.Channel.recv c
        pure ())
    pure ()
  -- The stock channel, same run and same message count.
  let nsStd ← bestNs n do
    let c ← Std.Channel.new (some n)
    for i in List.range n do
      let _ ← IO.wait (← Std.Channel.send c i)
      let _ ← IO.wait (← Std.Channel.recv c)
  -- The `Async` loop skeleton with no channel: the CPS closure chain and the `forIn`/`bind`, per message.
  let nsLoopAsync ← bestNs n do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let _ ← Runtime.run e (do
      for _ in List.range n do (pure () : LeanIn.Task.Async Unit)
      for _ in List.range n do (pure () : LeanIn.Task.Async Unit))
    pure ()
  -- The `IO` loop skeleton alone, per message.
  let nsLoopIo ← bestNs n do
    for _ in List.range (2 * n) do pure ()
  -- The served transaction and the enqueue half, **per operation**. A full capacity-1 channel's `trySend` runs
  -- the served branch's `else`: `prune` the two waiter lists, check the room, write the state back, enqueue
  -- nothing. A roomy channel's `trySend`/`tryRecv` run the `then`: the same prune and check, then the enqueue or
  -- the dequeue and the wake. `nsOpEnqueue` is the public difference between the two, and `nsEnqueue` is that
  -- difference per message.
  let nsOpFull ← bestNs (2 * n) do
    let c ← LeanIn.Task.Sync.Channel.new Nat 1
    let _ ← LeanIn.Task.Sync.Channel.trySend c 0 noWaiterPush
    for i in List.range (2 * n) do
      let _ ← LeanIn.Task.Sync.Channel.trySend c i noWaiterPush
  let nsOpServed ← bestNs (2 * n) do
    let c ← LeanIn.Task.Sync.Channel.new Nat n
    for i in List.range n do
      let _ ← LeanIn.Task.Sync.Channel.trySend c i noWaiterPush
    for _ in List.range n do
      let _ ← LeanIn.Task.Sync.Channel.tryRecv c noWaiterPush
  -- The parked waiter's cell, per registration. `onReady` carries the registering step's context, which is
  -- never used here — the cell is never resolved, so nothing is ever delivered.
  let benchCtx : LeanIn.Task.Ctx :=
    { cancel := ← LeanIn.Task.Cancel.new
    , resume := noWaiterPush
    , routeAt := fun _ => noWaiterPush
    , resumeShared := noWaiterPush
    , ownerWake := none
    , executorToken := none
    , «local» := {} }
  let nsJoinPark ← bestNs k do
    for _ in List.range k do
      let j ← LeanIn.Task.Join.new (α := Unit)
      LeanIn.Task.Join.onReady j benchCtx (fun _ _ => pure ())
  -- One step, per step.
  let cancel ← LeanIn.Task.Cancel.new
  let nsStep ← bestNs k do
    for _ in List.range k do
      let it := LeanIn.Task.Item.stamp (LeanIn.Task.Item.ofAction (pure ())) cancel
      if it.cancel.isNone then IO.println "chanunit: the stamp left the token empty"
  -- The `Ctx` record's three `BaseIO` closure fields, per construction; the owner-wake field is `none` here,
  -- so it builds no fourth closure.
  let nsCtx ← bestNs k do
    for _ in List.range k do
      let ctx : LeanIn.Task.Ctx :=
        { cancel := cancel
        , resume := fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit)
        , routeAt := fun (_ : Nat) (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit)
        , resumeShared := fun (_ : LeanIn.Task.Item) => (pure () : BaseIO Unit)
        , ownerWake := none
        , executorToken := none
        , «local» := {} }
      if ctx.cancel.id == 0 then IO.println "chanunit: the ctx has no token"
  -- This window's native calibration: a native `Task` spawned and joined.
  let nsNative ← bestNs k do
    for _ in List.range k do
      let t ← IO.asTask (pure ()) _root_.Task.Priority.default
      let _ ← IO.wait t
  let nsServedTx := 2 * nsOpServed - nsLoopIo
  let nsOpEnqueue := nsOpServed - nsOpFull
  let nsEnqueue := 2 * nsOpEnqueue
  let ours := max 1 nsWhole
  return s!"n={n}|nsWhole={ours}|nsStd={nsStd}|chanRatioPct={nsStd * 100 / ours}|nsServedTx={nsServedTx}|nsEnqueue={nsEnqueue}|nsOpEnqueue={nsOpEnqueue}|nsOpServed={nsOpServed}|nsLoopAsync={nsLoopAsync}|nsLoopIo={nsLoopIo}|nsChanWork={nsWhole - nsLoopAsync}|nsJoinPark={nsJoinPark}|nsStep={nsStep}|nsCtx={nsCtx}|nsNative={nsNative}|load={← chanLoadAvg}"

/-- Print the served channel operation's decomposition alone: the whole served send/receive, its parts, and
the stock channel beside it, all in one run. Diagnostic, printed and never asserted — `lake exe controls
--runtime-chan`, and the same `chanunit|` line is printed from `--runtime-sync` beside `syncbench|`. -/
def runtimeChan : IO UInt32 := do
  IO.println s!"chanunit|{← chanDecomp}"
  return 0

/-- **SC13's mode.** One invocation, one `Runtime.run`: the mutex clause, the channel flood with its
control, the semaphore's count, and the three cancellation laws, each probe non-parking so a locked-out
or lost-value production state prints a field rather than hanging. -/
def runtimeSync : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let order ← IO.mkRef ([] : List String)
  let aResultRef ← IO.mkRef (0 : Nat)
  let bResultRef ← IO.mkRef (0 : Nat)
  let tryAccRef ← IO.mkRef (0 : Nat)
  let tryRejRef ← IO.mkRef (0 : Nat)
  let parkedRef ← IO.mkRef (0 : Nat)
  let ctlAccRef ← IO.mkRef (0 : Nat)
  let ctlRejRef ← IO.mkRef (0 : Nat)
  let semAccRef ← IO.mkRef (0 : Nat)
  let semRejRef ← IO.mkRef "no"
  let semAfterRef ← IO.mkRef "no"
  let lockRef ← IO.mkRef "no"
  let recvRef ← IO.mkRef "none"
  let ghostRef ← IO.mkRef "none"
  let sendAccRef ← IO.mkRef "no"
  let record (s : String) : IO Unit := order.modify (fun l => l ++ [s])
  let setNat (r : IO.Ref Nat) (v : Nat) : IO Unit := do r.set v
  let addNat (r : IO.Ref Nat) (v : Nat) : IO Unit := do r.modify (fun x => x + v)
  let setStr (r : IO.Ref String) (v : String) : IO Unit := do r.set v
  let gateResolve (p : IO.Promise (Except IO.Error Unit)) : IO Unit := do p.resolve (Except.ok ())

  let cap := 2
  let sent := cap + 1

  let m ← LeanIn.Task.Sync.Mutex.new
  let aGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let bGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let bReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))

  let unrelatedFirst : LeanIn.Task.Async Unit := do
    let _ ← Runtime.Leaf.awaitPromiseE hooks bReady
    record "u"
    gateResolve aGate
  let unrelatedSecond : LeanIn.Task.Async Unit := do
    record "u"
    gateResolve bGate
  let holderB : LeanIn.Task.Async Nat := do
    gateResolve bReady
    LeanIn.Task.Sync.Mutex.lock m
    record "b-enter"
    let _ ← LeanIn.Task.Async.spawn unrelatedSecond
    let _ ← Runtime.Leaf.awaitPromiseE hooks bGate
    record "b-exit"
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Sync.Mutex.unlock m push
    return 9
  let holderA : LeanIn.Task.Async Nat := do
    LeanIn.Task.Sync.Mutex.lock m
    record "a-enter"
    let hb ← LeanIn.Task.Async.spawn holderB
    let _ ← LeanIn.Task.Async.spawn unrelatedFirst
    let _ ← Runtime.Leaf.awaitPromiseE hooks aGate
    record "a-exit"
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Sync.Mutex.unlock m push
    let vb ← LeanIn.Task.Async.await hb
    setNat bResultRef vb
    return 7

  let program : LeanIn.Task.Async Unit := do
    let ha ← LeanIn.Task.Async.spawn holderA
    let va ← LeanIn.Task.Async.await ha
    setNat aResultRef va

    -- the flood: `sent` non-parking sends against a channel of `cap`, then the same count again with
    -- `recv` draining as they park; the control channel is the same count into a channel with room.
    let c ← LeanIn.Task.Sync.Channel.new Nat cap
    for i in List.range sent do
      let push ← LeanIn.Task.Async.push
      let ok ← LeanIn.Task.Sync.Channel.trySend c (100 + i) push
      addNat (if ok == .sent then tryAccRef else tryRejRef) 1
    let senders ← (List.range sent).mapM (fun i => LeanIn.Task.Async.spawn (do
      let _ ← LeanIn.Task.Sync.Channel.send c (200 + i)
      addNat parkedRef 1))
    for _ in List.range sent do
      let _ ← LeanIn.Task.Sync.Channel.recv c
      pure ()
    for h in senders do
      let _ ← LeanIn.Task.Async.await h
      pure ()

    let ctl ← LeanIn.Task.Sync.Channel.new Nat sent
    for i in List.range sent do
      let push ← LeanIn.Task.Async.push
      let ok ← LeanIn.Task.Sync.Channel.trySend ctl (300 + i) push
      addNat (if ok == .sent then ctlAccRef else ctlRejRef) 1

    -- the semaphore's count: two permits, a third refused, one release, one more admitted.
    let sem ← LeanIn.Task.Sync.Semaphore.new 2
    let s1 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    let s2 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    let s3 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    setNat semAccRef ((if s1 then 1 else 0) + (if s2 then 1 else 0))
    setStr semRejRef (if s3 then "yes" else "no")
    let semPush ← LeanIn.Task.Async.push
    LeanIn.Task.Sync.Semaphore.release sem semPush
    let s4 ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    setStr semAfterRef (if s4 then "yes" else "no")

    -- (a) a cancelled lock waiter is not granted the lock: this computation holds the mutex, the
    -- waiter parks on it, the waiter is cancelled, the mutex is released, and a non-parking tryLock
    -- reads whether the permit is still there.
    let m2 ← LeanIn.Task.Sync.Mutex.new
    let wReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    LeanIn.Task.Sync.Mutex.lock m2
    let w ← LeanIn.Task.Async.spawn (do
      gateResolve wReady
      LeanIn.Task.Sync.Mutex.lock m2)
    let _ ← Runtime.Leaf.awaitPromiseE hooks wReady
    let wPush ← LeanIn.Task.Async.push
    Runtime.Leaf.cancel hooks w wPush ()
    LeanIn.Task.Sync.Mutex.unlock m2 wPush
    let got ← LeanIn.Task.Sync.Mutex.tryLock m2
    setStr lockRef (if got then "yes" else "no")

    -- (b) a cancelled receiver consumes no message: the receiver parks on an empty channel, is
    -- cancelled, one value is sent, and a non-parking tryRecv reads whether it is still there.
    let rc ← LeanIn.Task.Sync.Channel.new Nat 1
    let rReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let r ← LeanIn.Task.Async.spawn (do
      gateResolve rReady
      let _ ← LeanIn.Task.Sync.Channel.recv rc
      pure ())
    let _ ← Runtime.Leaf.awaitPromiseE hooks rReady
    let rPush ← LeanIn.Task.Async.push
    Runtime.Leaf.cancel hooks r rPush ()
    let _ ← LeanIn.Task.Sync.Channel.send rc 42
    pure ()
    -- The receiver's value is taken by its own stock task once the send resolves its queue entry; that
    -- task runs on the pool, so the probe waits for a stock completion scheduled after the send before
    -- reading the channel. The wait is a completion, not a clock.
    let settle ← IO.asTask (pure (Except.ok () : Except IO.Error Unit)) _root_.Task.Priority.default
    let _ ← Runtime.Leaf.awaitTask hooks settle
    let gotRPush ← LeanIn.Task.Async.push
    let gotR ← LeanIn.Task.Sync.Channel.tryRecv rc gotRPush
    setStr recvRef (match gotR with | .value _ => "present" | _ => "lost")

    -- (c) a cancelled sender consumes no slot: the sender parks on a full channel, is cancelled,
    -- one value is drained, and a non-parking trySend reads whether a slot is free and whether the
    -- cancelled sender's value has appeared.
    let sc ← LeanIn.Task.Sync.Channel.new Nat 1
    let scPush ← LeanIn.Task.Async.push
    let _ ← LeanIn.Task.Sync.Channel.trySend sc 901 scPush
    let sReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let s ← LeanIn.Task.Async.spawn (do
      gateResolve sReady
      let _ ← LeanIn.Task.Sync.Channel.send sc 999
      pure ())
    let _ ← Runtime.Leaf.awaitPromiseE hooks sReady
    let sPush ← LeanIn.Task.Async.push
    Runtime.Leaf.cancel hooks s sPush ()
    let _ ← LeanIn.Task.Sync.Channel.tryRecv sc sPush
    let sentOk ← LeanIn.Task.Sync.Channel.trySend sc 555 sPush
    let held ← LeanIn.Task.Sync.Channel.tryRecv sc sPush
    setStr sendAccRef (if sentOk == .sent then "yes" else "no")
    setStr ghostRef (match held with
      | .value v => if v == 999 then "present" else "absent"
      | _        => "absent")
    pure ()

  let runAt ← IO.monoNanosNow
  let _ ← Runtime.run e program
  let returnedAt ← IO.monoNanosNow
  let ord ← order.get
  IO.println s!"sync|cap={cap}|order={String.intercalate "," ord}|aResult={← aResultRef.get}|bResult={← bResultRef.get}|sent={sent}|tryAccepted={← tryAccRef.get}|tryRejected={← tryRejRef.get}|parkedDelivered={← parkedRef.get}|controlAccepted={← ctlAccRef.get}|controlRejected={← ctlRejRef.get}|semAccepted={← semAccRef.get}|semRejected={← semRejRef.get}|semAfterRelease={← semAfterRef.get}|cancelLockAcquired={← lockRef.get}|cancelRecvValue={← recvRef.get}|cancelSendGhost={← ghostRef.get}|cancelSendAccepted={← sendAccRef.get}|runUs={(returnedAt - runAt) / 1000}"
  IO.println syncCtlLine
  let bench ← syncBench
  IO.println s!"syncbench|{bench}"
  waiterBench
  IO.println s!"chanunit|{← chanDecomp}"
  return 0

/-- The service run's own annotations, appended under one `Std.Mutex`: the ordered `events` list of
`(isBegin, id)` the mode reduces to `liveHighWater`, the outcome lists each body appends where it
happened, and the online readings `live`/`parked` with their running maxima. The bodies and the
client's read of the admission log take the same lock, so a begin the client sees is a begin the
record holds. -/
private structure ServiceLog where
  events : List (Bool × Nat) := []
  completed : List Nat := []
  closed : List Nat := []
  responded : List Nat := []
  errored : List Nat := []
  live : Nat := 0
  parked : Nat := 0
  parkedHigh : Nat := 0
  deadlineFired : Bool := false

/-- The `service|` record's fields, in the order the mode prints them. -/
def serviceFields : List String :=
  ["bound", "offered", "accepted", "completed", "closed", "liveHighWater", "parkedAtPeak",
   "requests", "responded", "errored", "deadlineFired", "carrier", "runUs"]

/-- One field of a `key=value|…` record: its value when the key appears exactly once and nonempty,
and `none` when it is absent, repeated or empty — so a value is never bound from a neighbour. -/
def serviceField (rec key : String) : Option String :=
  let vals := (rec.splitOn "|").filterMap (fun tok =>
    match tok.splitOn "=" with
    | [k, v] => if k == key then some v else none
    | _      => none)
  match vals with
  | [v] => if v == "" then none else some v
  | _   => none

/-- A nonempty natural field. -/
def serviceNat (rec key : String) : Option Nat :=
  (serviceField rec key).bind String.toNat?

/-- The record's fields are exactly `serviceFields`, in order, each nonempty. -/
def serviceShaped (rec : String) : Bool :=
  let toks := rec.splitOn "|"
  toks.length == serviceFields.length &&
  (toks.zip serviceFields).all (fun (tok, key) =>
    match tok.splitOn "=" with
    | [k, v] => k == key && v != ""
    | _      => false)

/-- A bracketed `[i,…]` identity list as a multiset of naturals. An empty body, an empty entry or a
non-natural entry yields `none`, so a dropped, doubled or malformed entry is rejected before any
membership is compared. -/
def serviceIds (rec key : String) : Option (List Nat) :=
  (serviceField rec key).bind fun v =>
    if v.startsWith "[" && v.endsWith "]" then
      let body := ((v.drop 1).dropEnd 1).toString
      (body.splitOn ",").mapM (fun s => String.toNat? s)
    else none

/-- Two identity lists hold the same ids with the same multiplicities. -/
def serviceMultisetEq (a b : List Nat) : Bool :=
  a.length == b.length &&
  a.all (fun x => (a.filter (fun y => y == x)).length == (b.filter (fun y => y == x)).length)

/-- Obligation 1 (`Service.NoDrop`): `completed ∪ closed` is exactly `accepted`, and both paths are
populated — so the equality is not carried by one path alone. -/
def serviceNoDropOk (rec : String) : Bool :=
  match serviceIds rec "accepted", serviceIds rec "completed", serviceIds rec "closed" with
  | some acc, some comp, some clo =>
      !comp.isEmpty && !clo.isEmpty && serviceMultisetEq (comp ++ clo) acc
  | _, _, _ => false

/-- Obligation 2 (`Service.Bounded`): the live high-water is within the bound and reaches it, and the
mode's second reading of the same count reaches it too. -/
def serviceBoundedOk (rec : String) : Bool :=
  match serviceNat rec "bound", serviceNat rec "liveHighWater", serviceNat rec "parkedAtPeak" with
  | some b, some lhw, some pap => 1 <= b && lhw <= b && lhw == b && pap == b
  | _, _, _ => false

/-- Obligation 3 (`Service.RequestsResolved` and `Service.PendingWithinLive`): `responded ∪ errored`
is exactly `requests`, disjointly, and the deadline fired — with both outcome paths populated. -/
def serviceResolvedOk (rec : String) : Bool :=
  match serviceIds rec "requests", serviceIds rec "responded", serviceIds rec "errored" with
  | some req, some resp, some err =>
      serviceField rec "deadlineFired" == some "yes" &&
      !resp.isEmpty && !err.isEmpty &&
      serviceMultisetEq (resp ++ err) req &&
      resp.all (fun x => !(err.contains x))
  | _, _, _ => false

/-- The record satisfies every binding of the contract: it is shaped as `serviceFields`, and each of
the three obligations holds, read from its own named fields. -/
def serviceOk (rec : String) : Bool :=
  serviceShaped rec && serviceNoDropOk rec && serviceBoundedOk rec && serviceResolvedOk rec

/-- The checker's verdict as one word, so a reading is `accepted` or `rejected` and nothing else. -/
def serviceReading (b : Bool) : String := if b then "accepted" else "rejected"

/-- A well-formed `service|` record, built from the record syntax and the expected values rather than
from the mode's output, so the checker's controls cannot agree with the mode by construction. -/
def serviceGoodRec : String :=
  "bound=2|offered=[0,1,2,3,4]|accepted=[0,1,2,3,4]|completed=[0,2,4]|closed=[1,3]|liveHighWater=2|parkedAtPeak=2|requests=[0,1,2,3,4]|responded=[0,2,4]|errored=[1,3]|deadlineFired=yes|carrier=100|runUs=1"

/-- A connection silently dropped (O1). -/
def serviceNearMissing : String := serviceGoodRec.replace "completed=[0,2,4]" "completed=[0,2]"

/-- A connection terminated twice (O1). -/
def serviceNearDoubled : String := serviceGoodRec.replace "closed=[1,3]" "closed=[0,1,3]"

/-- The bound not held (O2). -/
def serviceNearOverBound : String := serviceGoodRec.replace "liveHighWater=2" "liveHighWater=3"

/-- A reader that never saw the populated state (O2's negative control). -/
def serviceNearZeroPeak : String := serviceGoodRec.replace "liveHighWater=2" "liveHighWater=0"

/-- A request left silently unresolved (O3). -/
def serviceNearUnresolved : String := serviceGoodRec.replace "requests=[0,1,2,3,4]" "requests=[0,1,2,3,4,5]"

/-- An O3 reader that never exercised the deadline path. -/
def serviceNearNoDeadline : String :=
  (serviceGoodRec.replace "deadlineFired=yes" "deadlineFired=no").replace "errored=[1,3]" "errored=[]"

/-- The mode's own checker readings, on a well-formed record and on each near miss: `accepted` then
`rejected` when the checker discriminates. -/
def serviceCtlLine : String :=
  "servicectl|recordGood=" ++ serviceReading (serviceOk serviceGoodRec) ++
  "|missingId=" ++ serviceReading (serviceOk serviceNearMissing) ++
  "|doubled=" ++ serviceReading (serviceOk serviceNearDoubled) ++
  "|overBound=" ++ serviceReading (serviceOk serviceNearOverBound) ++
  "|zeroPeak=" ++ serviceReading (serviceOk serviceNearZeroPeak) ++
  "|unresolved=" ++ serviceReading (serviceOk serviceNearUnresolved) ++
  "|noDeadline=" ++ serviceReading (serviceOk serviceNearNoDeadline)

/-- **SC14 — the service's own obligations at the executor boundary.**

An accept loop of ours serves `n` connections on one carrier, and `Std.Async`'s client is the peer.
Each connection's body `recv`s the id the client staged, appends `begin id` to a `Std.Mutex`-guarded
log as its first action, then produces its staged response: id `1`'s response is `Runtime.Time.never`, so
its deadline fires; id `3`'s response fails with a staged error; ids `0`, `2`, `4` echo and stay live
until the client closes them. The client connects every socket and sends the staged ids last, waits
until the log holds the bound's worth of begins, and then reads each admitted socket in the server's
own begin order and closes it — so the read order is the server's, not the scheduler's, and no read
waits on a socket the loop has not admitted.

The one `service|` record binds the three obligations to their own fields: `completed ∪ closed =
accepted` (`Service.NoDrop`), `liveHighWater ≤ bound` with `liveHighWater = bound`
(`Service.Bounded`), and `responded ∪ errored = requests` with `deadlineFired = yes`
(`Service.RequestsResolved` / `Service.PendingWithinLive`). `offered` and `carrier` are recorded;
`runUs` is printed and never asserted. The mode also prints its own checker's verdicts on a
well-formed record and on near misses on a `servicectl|` line.

Diagnostic: `lake exe controls --runtime-service [--bound=2]`. -/
def runtimeService (bound : Nat) : IO UInt32 := do
  let n := 5
  let timeout : Std.Time.Millisecond.Offset := 100
  let sendOrder : List Nat := [0, 2, 4, 1, 3]
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let keep ← IO.mkRef l
  let addrRef ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let svc ← Std.Mutex.new ({} : ServiceLog)
  let svcRead : IO ServiceLog := svc.atomically get
  let svcWrite (f : ServiceLog → ServiceLog) : IO Unit := svc.atomically do set (f (← get))
  let carrier ← IO.getTID
  let startAt ← IO.mkRef (0 : Nat)
  let body : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit := fun c => do
    -- The connection's own failure is its outcome, recorded before it is raised: the loop awaits every
    -- spawned body, so a body that raised would fail the run rather than close one connection. Catch it
    -- here, at the connection boundary, so the run returns and the record carries `closed`/`errored`.
    try
      match ← Runtime.Conn.recv c hooks 1 with
      | none => pure ()
      | some bs =>
        let id := (bs.get! 0).toNat
        monadLift (svcWrite fun s =>
          { s with events := s.events ++ [(true, id)], live := s.live + 1,
                   parked := s.parked + 1, parkedHigh := max s.parkedHigh (s.parked + 1) })
        let endConn (ok : Bool) : LeanIn.Task.EAsync IO.Error Unit := do
          monadLift (svcWrite fun s =>
            { s with events := s.events ++ [(false, id)], live := s.live - 1, parked := s.parked - 1 })
          if ok then pure () else throw (.userError "connection did not complete")
        if id == 1 then
          let fired ← LeanIn.Task.EAsync.ofAsync (Runtime.Time.withTimeout clock timeout
            (Runtime.Time.never : LeanIn.Task.Async Unit))
          monadLift (svcWrite fun s =>
            { s with errored := s.errored ++ [id], closed := s.closed ++ [id],
                     deadlineFired := fired.isNone })
          endConn false
        else if id == 3 then
          monadLift (svcWrite fun s =>
            { s with errored := s.errored ++ [id], closed := s.closed ++ [id] })
          endConn false
        else
          Runtime.Conn.send c hooks bs
          monadLift (svcWrite fun s => { s with responded := s.responded ++ [id] })
          match ← Runtime.Conn.recv c hooks 65536 with
          | none =>
            monadLift (svcWrite fun s => { s with completed := s.completed ++ [id] })
            endConn true
          | some _ => endConn true
    catch _ => pure ()
  let server ← IO.asTask (Runtime.run e (do
    let a ← Runtime.Listener.sockName (← keep.get)
    addrRef.set (some a)
    startAt.set (← IO.monoNanosNow)
    let r ← Runtime.serveBounded hooks (← keep.get) bound n body
    return r)) _root_.Task.Priority.dedicated
  let addr ← do
    let mut a : Option Std.Net.SocketAddress := none
    while a.isNone do a ← addrRef.get
    pure (a.getD (Runtime.loopback 0))
  -- The client's close discipline is the loop's admission policy: the loop admits `bound` and then
  -- waits on a permit, so a close is what releases one. The client reads and closes in the server's
  -- begin order as each begin arrives, and it reads nothing until it has seen `bound` begins — which is
  -- what makes the live high-water `bound` structural rather than a race.
  Std.Async.Async.block do
    let entries ← sendOrder.mapM (fun id => do
      let c ← Std.Async.TCP.Socket.Client.mk
      c.connect addr
      c.send (ByteArray.mk #[UInt8.ofNat id])
      return (id, c))
    let beginsNow : Std.Async.Async (List Nat) := do
      let s ← svcRead
      return (s.events.filter (fun ev => ev.1)).map (fun ev => ev.2)
    let waitFor (k : Nat) : Std.Async.Async Unit := do
      let mut seen ← beginsNow
      while seen.length < k do
        Std.Async.sleep 1
        seen ← beginsNow
      pure ()
    waitFor bound
    for k in List.range n do
      waitFor (k + 1)
      let ids ← beginsNow
      let id := ids.getD k 0
      match entries.find? (fun (i, _) => i == id) with
      | some (_, c) =>
        let _ ← c.recv? 65536
        c.shutdown
      | none => pure ()
  let outcome ← IO.wait server
  let returnedAt ← IO.monoNanosNow
  match outcome with
  | .error err => IO.println s!"service|failed={err}"; return 1
  | .ok (.error err) => IO.println s!"service|failed={err}"; return 1
  | .ok (.ok ()) =>
    let s ← svc.atomically get
    let begins := (s.events.filter (fun ev => ev.1)).map (fun ev => ev.2)
    -- `accepted`/`requests` are multisets: the order bodies began in belongs to the scheduler, so they
    -- are read out in ascending id order, which is the same ids whichever order the loop admitted them.
    let acc := (List.range n).filter (fun i => begins.contains i)
    let mut live := 0
    let mut high := 0
    for ev in s.events do
      live := if ev.1 then live + 1 else live - 1
      high := max high live
    let br (xs : List Nat) : String := "[" ++ String.intercalate "," (xs.map toString) ++ "]"
    let df := if s.deadlineFired then "yes" else "no"
    let runUs := (returnedAt - (← startAt.get)) / 1000
    IO.println s!"service|bound={bound}|offered={br (List.range n)}|accepted={br acc}|completed={br s.completed}|closed={br s.closed}|liveHighWater={high}|parkedAtPeak={s.parkedHigh}|requests={br acc}|responded={br s.responded}|errored={br s.errored}|deadlineFired={df}|carrier={carrier}|runUs={runUs}"
    IO.println serviceCtlLine
    -- The service run's own measurement, printed and never asserted: the whole run's wall time in
    -- microseconds, its per-connection share, and the connections per second that share implies.
    let connsPerSec := if runUs == 0 then 0 else n * 1000000 / runUs
    IO.println s!"servicebench|n={n}|bound={bound}|runUs={runUs}|usPerConn={runUs / n}|connsPerSec={connsPerSec}"
    return 0

/-- The `context|` record's fields, in the order the mode prints them. -/
def registryCtxFields : List String :=
  ["root", "scope", "child", "unrelated", "childAfterPark", "carrierCount", "carrier",
   "childTid", "childOnCarrier", "trace", "runUs"]

/-- The `registry|` record's fields, in the order the mode prints them. -/
def registryRegFields : List String :=
  ["k", "heldBefore", "begins", "liveHighWater", "cancelled", "completions",
   "completedAtDrainReturn", "liveAtDrainReturn", "heldAfter", "drainReturned",
   "cancelOutcome", "cancelledEndByHandler", "carrier", "runUs"]

/-- The record's fields are exactly `fields`, in order, each nonempty. -/
def registryShaped (rec : String) (fields : List String) : Bool :=
  let toks := rec.splitOn "|"
  toks.length == fields.length &&
  (toks.zip fields).all (fun (tok, key) =>
    match tok.splitOn "=" with
    | [k, v] => k == key && v != ""
    | _      => false)

/-- SC15-O1 as a detector: the spawned child read the value its client task installed, the unrelated
computation read the default, the install took effect (`scope ≠ root`), the read happened on the
carrier the root drives, and it happened in the child's resumed step. Every operand is read from its
own named field. -/
def contextOk (rec : String) : Bool :=
  registryShaped rec registryCtxFields &&
  match serviceNat rec "child", serviceNat rec "scope", serviceNat rec "root",
        serviceNat rec "unrelated", serviceField rec "childAfterPark",
        serviceField rec "childOnCarrier", serviceField rec "childTid",
        serviceField rec "carrier" with
  | some child, some scope, some root, some unrelated, some afterPark, some onCarrier,
    some childTid, some carrier =>
      child == scope && unrelated == root && scope != root &&
      afterPark == "yes" && onCarrier == "yes" && childTid == carrier
  | _, _, _, _, _, _, _, _ => false

/-- SC15-O2 as a detector: the registry held `k` handles and all began, every held handler is
accounted for, the drain returned only after the completing handlers finished, the live count fell to
zero and nothing was left held — with the affirmative control that the live high-water reached the
held count. -/
def registryO2Ok (rec : String) : Bool :=
  match serviceNat rec "k", serviceNat rec "heldBefore", serviceNat rec "begins",
        serviceNat rec "liveHighWater", serviceNat rec "cancelled", serviceNat rec "completions",
        serviceNat rec "completedAtDrainReturn", serviceNat rec "liveAtDrainReturn",
        serviceNat rec "heldAfter" with
  | some k, some heldBefore, some begins, some high, some cancelled, some completions,
    some atDrainReturn, some liveAtDrainReturn, some heldAfter =>
      heldBefore == k && begins == k && completions + cancelled == heldBefore &&
      atDrainReturn == completions && liveAtDrainReturn == 0 && heldAfter == 0 &&
      high == heldBefore && heldBefore != 0
  | _, _, _, _, _, _, _, _, _ => false

/-- SC15-O3 as a detector: a caller still awaiting a handle the drain took gets the cancellation, no
step of the cancelled handler ran afterwards, the cancelled handle was not left behind, and the drain
terminated. -/
def registryO3Ok (rec : String) : Bool :=
  serviceField rec "drainReturned" == some "yes" &&
  serviceField rec "cancelOutcome" == some "error" &&
  serviceField rec "cancelledEndByHandler" == some "no" &&
  serviceNat rec "heldAfter" == some 0

/-- The record satisfies every binding of the registry clause: it is shaped as `registryRegFields`,
and both obligations hold, read from their own named fields. -/
def registryOk (rec : String) : Bool :=
  registryShaped rec registryRegFields && registryO2Ok rec && registryO3Ok rec

/-- A well-formed `context|` record, built from the record syntax and the expected values rather than
from the mode's output, so the checker's controls cannot agree with the mode by construction. -/
def contextGoodRec : String :=
  "root=0|scope=7|child=7|unrelated=0|childAfterPark=yes|carrierCount=1|carrier=100|childTid=100|childOnCarrier=yes|trace=sc15|runUs=1"

/-- A well-formed `registry|` record, likewise. -/
def registryGoodRec : String :=
  "k=4|heldBefore=4|begins=4|liveHighWater=4|cancelled=1|completions=3|completedAtDrainReturn=3|liveAtDrainReturn=0|heldAfter=0|drainReturned=yes|cancelOutcome=error|cancelledEndByHandler=no|carrier=100|runUs=1"

/-- No inheritance: the child read the default. -/
def registryCtxNearChildNotInherited : String := contextGoodRec.replace "child=7" "child=0"

/-- The installed value leaked to a computation the client did not spawn. -/
def registryCtxNearSiblingLeak : String := contextGoodRec.replace "unrelated=0" "unrelated=7"

/-- The drain returned before the outstanding handlers finished: the live count is still up and the
snapshot's completion count is short. -/
def registryRegNearDrainEarly : String :=
  (registryGoodRec.replace "completedAtDrainReturn=3" "completedAtDrainReturn=0").replace
    "liveAtDrainReturn=0" "liveAtDrainReturn=3"

/-- Handles left behind by the drain. -/
def registryRegNearHeldLeft : String := registryGoodRec.replace "heldAfter=0" "heldAfter=1"

/-- A step of the cancelled handler ran after its cancellation. -/
def registryRegNearCancelledRanOn : String :=
  registryGoodRec.replace "cancelledEndByHandler=no" "cancelledEndByHandler=yes"

/-- The mode's own checker readings, on a well-formed pair and on each near miss: `accepted` then
`rejected` when the checker discriminates. -/
def registryCtlLine : String :=
  "registryctl|recordGood=" ++ serviceReading (contextOk contextGoodRec && registryOk registryGoodRec) ++
  "|childNotInherited=" ++ serviceReading (contextOk registryCtxNearChildNotInherited && registryOk registryGoodRec) ++
  "|siblingLeak=" ++ serviceReading (contextOk registryCtxNearSiblingLeak && registryOk registryGoodRec) ++
  "|drainEarly=" ++ serviceReading (contextOk contextGoodRec && registryOk registryRegNearDrainEarly) ++
  "|heldLeft=" ++ serviceReading (contextOk contextGoodRec && registryOk registryRegNearHeldLeft) ++
  "|cancelledRanOn=" ++ serviceReading (contextOk contextGoodRec && registryOk registryRegNearCancelledRanOn)

/-- The registry clause's own annotations, appended under one `Std.Mutex`: the ids in begin order, the
ids whose connection lifetime ended (a handler's own end, or the canceller's end for the handle it
cancelled), the online live count and its running maximum, and the number of handlers that reached
their own end. -/
private structure RegistryLog where
  begins : List Nat := []
  ends : List Nat := []
  live : Nat := 0
  liveHigh : Nat := 0
  handled : Nat := 0

/-- **SC15 — the task-local context is inherited, and the registry drains.**

One invocation, on one carrier, reads three things. The context clause installs a `Task.Local` on a
client computation (`Async.withLocal`), spawns a child from it, and has the child read `Async.local`
in a *resumed* step after parking on a gate: the child reads the installed value, a computation
spawned outside the scope reads the default, and no step's signature gains a parameter. The registry
clause registers `k` handlers that begin and park, cancels one, and drains: the drain returns only
after the completing handlers have finished, leaves nothing held, and a caller still holding the
cancelled handle gets the cancellation rather than a hang. The mode also prints this mode's own
checker's verdicts on a well-formed pair and on near misses on a `registryctl|` line, and three
measurement rows, printed and never asserted.

Diagnostic: `lake exe controls --runtime-registry`. -/
def runtimeRegistry : IO UInt32 := do
  let k := 4
  let benchN := 10000
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let carrier ← IO.getTID
  let startAt ← IO.mkRef (0 : Nat)
  -- MEASUREMENT (printed, never asserted): the add path, the drain path over already-resolved cells,
  -- and the same handles awaited from a bare List by hand.
  let benchReg ← LeanIn.Task.Registry.new (α := Unit)
  let benchE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let benchAddUs ← IO.mkRef (0 : Nat)
  let benchDrainUs ← IO.mkRef (0 : Nat)
  let benchHandUs ← IO.mkRef (0 : Nat)
  let benchProg : LeanIn.Task.EAsync IO.Error Unit := do
    let clock : IO Nat := IO.monoNanosNow
    let t0 ← monadLift clock
    let hs ← (List.range benchN).mapM (fun _ =>
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.spawn benchReg (pure () : LeanIn.Task.Async Unit)))
    let t1 ← monadLift clock
    benchAddUs.set (t1 - t0)
    for h in hs do let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    let t2 ← monadLift clock
    LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.drain benchReg)
    let t3 ← monadLift clock
    benchDrainUs.set (t3 - t2)
    let hs2 ← (List.range benchN).mapM (fun _ =>
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn (pure () : LeanIn.Task.Async Unit)))
    for h in hs2 do let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    let t4 ← monadLift clock
    for h in hs2 do let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    let t5 ← monadLift clock
    benchHandUs.set (t5 - t4)
  let benchOut ← Runtime.run benchE benchProg
  match benchOut with
  | .error err => IO.println s!"registrybench|failed={err}"
  | .ok () => pure ()
  -- The synchronized fake the context clause needs: two IO.Promise gates the mode's own steps
  -- resolve, so the order is enforced by awaits rather than by a clock or a socket.
  let l7 : LeanIn.Task.Local := { requestId := 7, deadline := none, trace := "sc15" }
  let signal ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let rootRef ← IO.mkRef (0 : Nat)
  let scopeRef ← IO.mkRef (0 : Nat)
  let childRef ← IO.mkRef (0 : Nat)
  let unrelatedRef ← IO.mkRef (0 : Nat)
  let traceRef ← IO.mkRef ""
  let childTidRef ← IO.mkRef (0 : UInt64)
  let childStepRef ← IO.mkRef (0 : Nat)
  -- The registry clause's gates and its one locked log.
  let release ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let allParked ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let allEnded ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let drainStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let log ← Std.Mutex.new ({} : RegistryLog)
  let logRead : IO RegistryLog := log.atomically get
  let logMod (f : RegistryLog → RegistryLog) : IO Unit := log.atomically do set (f (← get))
  let heldBeforeRef ← IO.mkRef (0 : Nat)
  let heldAfterRef ← IO.mkRef (0 : Nat)
  let snapshotRef ← IO.mkRef (none : Option RegistryLog)
  let drainUsRef ← IO.mkRef (0 : Nat)
  let drainReturnedRef ← IO.mkRef "no"
  let cancelOutcomeRef ← IO.mkRef "none"
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    -- CONTEXT
    let rootLocal ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.local
    rootRef.set rootLocal.requestId
    let bBody : LeanIn.Task.EAsync IO.Error Nat := do
      let l ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.local
      return l.requestId
    -- The child resolves the signal in its first step and parks; it reads `Async.local` only when it
    -- is resumed, so the value is read by a task scheduled on the carrier on its own token.
    let a1Body : LeanIn.Task.EAsync IO.Error (Nat × UInt64) := do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) signal : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks gate
      childStepRef.set 2
      let l ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.local
      let tid ← monadLift (IO.getTID : IO UInt64)
      return (l.requestId, tid)
    let aBody : LeanIn.Task.EAsync IO.Error (Nat × String × Nat × UInt64) := do
      let l ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.local
      let h ← LeanIn.Task.MonadAsync.spawn a1Body
      let _ ← Runtime.Leaf.awaitPromiseE hooks signal
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) gate : BaseIO Unit)
      let (child, tid) ← LeanIn.Task.MonadAwait.await h
      return (l.requestId, l.trace, child, tid)
    let bh ← LeanIn.Task.MonadAsync.spawn bBody
    let ah ← LeanIn.Task.MonadAsync.spawn (LeanIn.Task.Async.withLocal l7 aBody)
    let unrelated ← LeanIn.Task.MonadAwait.await bh
    let (scope, trace, child, childTid) ← LeanIn.Task.MonadAwait.await ah
    unrelatedRef.set unrelated
    scopeRef.set scope
    traceRef.set trace
    childRef.set child
    childTidRef.set childTid
    -- REGISTRY
    let handler (id : Nat) : LeanIn.Task.EAsync IO.Error Unit := do
      monadLift (logMod fun s =>
        { s with begins := s.begins ++ [id], live := s.live + 1,
                 liveHigh := max s.liveHigh (s.live + 1) })
      let begun ← monadLift logRead
      if begun.begins.length == k then monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) allParked : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks release
      monadLift (logMod fun s =>
        { s with ends := s.ends ++ [id], live := s.live - 1, handled := s.handled + 1 })
      let doneN ← monadLift logRead
      if doneN.handled == k - 1 then monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) allEnded : BaseIO Unit)
    let reg ← monadLift (LeanIn.Task.Registry.new (α := Except IO.Error Unit))
    let hs ← (List.range k).mapM (fun id =>
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.spawn reg (handler id)))
    let _ ← Runtime.Leaf.awaitPromiseE hooks allParked
    let heldBefore ← monadLift (LeanIn.Task.Registry.size reg)
    heldBeforeRef.set heldBefore
    match hs[k - 1]? with
    | none => pure ()
    | some h3 =>
      -- The connection's lifetime ends where the cancellation is issued (SC14's `endConn` shape), so
      -- the cancelling step appends the id to `ends`; the cancelled handler's own append is absent.
      let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
      monadLift (Runtime.Leaf.cancel hooks h3 push (.error (.userError "sc15")) : IO Unit)
      monadLift (logMod fun s => { s with ends := s.ends ++ [k - 1], live := s.live - 1 })
      let d : LeanIn.Task.EAsync IO.Error Unit := do
        monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) drainStarted : BaseIO Unit)
        let t0 ← monadLift (IO.monoNanosNow : IO Nat)
        LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.drain reg)
        let t1 ← monadLift (IO.monoNanosNow : IO Nat)
        drainUsRef.set (t1 - t0)
        let s ← monadLift logRead
        snapshotRef.set (some s)
      let dh ← LeanIn.Task.MonadAsync.spawn d
      let _ ← Runtime.Leaf.awaitPromiseE hooks drainStarted
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) release : BaseIO Unit)
      let _ ← LeanIn.Task.MonadAwait.await dh
      drainReturnedRef.set "yes"
      let _ ← Runtime.Leaf.awaitPromiseE hooks allEnded
      let co ← (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h3) :
        LeanIn.Task.EAsync IO.Error (Except IO.Error Unit))
      cancelOutcomeRef.set (match co with | .error _ => "error" | .ok _ => "ok")
      let heldAfter ← monadLift (LeanIn.Task.Registry.size reg)
      heldAfterRef.set heldAfter
  startAt.set (← IO.monoNanosNow)
  let outcome ← Runtime.run e program
  match outcome with
  | .error err => IO.println s!"registry|failed={err}"; return 1
  | .ok () =>
    let finalLog ← logRead
    let root0 ← rootRef.get
    let scope ← scopeRef.get
    let child ← childRef.get
    let unrelated ← unrelatedRef.get
    let trace ← traceRef.get
    let childTid ← childTidRef.get
    let childStep ← childStepRef.get
    let heldBefore ← heldBeforeRef.get
    let heldAfter ← heldAfterRef.get
    let snap ← snapshotRef.get
    let drainUs ← drainUsRef.get
    let drainReturned ← drainReturnedRef.get
    let cancelOutcome ← cancelOutcomeRef.get
    let returnedAt ← IO.monoNanosNow
    let runUs := (returnedAt - (← startAt.get)) / 1000
    let childOnCarrier := if childTid == carrier then "yes" else "no"
    let childAfterPark := if childStep == 2 then "yes" else "no"
    let completions := finalLog.handled
    let cancelled := 1
    let liveHighWater := finalLog.liveHigh
    let begins := finalLog.begins.length
    let completedAtDrainReturn := match snap with | some s => s.handled | none => 0
    let liveAtDrainReturn := match snap with | some s => s.live | none => 0
    let threes := (finalLog.ends.filter (fun x => x == k - 1)).length
    let cancelledEndByHandler := if threes >= 2 then "yes" else "no"
    IO.println s!"context|root={root0}|scope={scope}|child={child}|unrelated={unrelated}|childAfterPark={childAfterPark}|carrierCount=1|carrier={carrier}|childTid={childTid}|childOnCarrier={childOnCarrier}|trace={trace}|runUs={runUs}"
    IO.println s!"registry|k={k}|heldBefore={heldBefore}|begins={begins}|liveHighWater={liveHighWater}|cancelled={cancelled}|completions={completions}|completedAtDrainReturn={completedAtDrainReturn}|liveAtDrainReturn={liveAtDrainReturn}|heldAfter={heldAfter}|drainReturned={drainReturned}|cancelOutcome={cancelOutcome}|cancelledEndByHandler={cancelledEndByHandler}|carrier={carrier}|runUs={runUs}"
    IO.println registryCtlLine
    IO.println s!"registrybench|n={benchN}|addUs={(← benchAddUs.get) / 1000}|drainUs={(← benchDrainUs.get) / 1000}|usPerHandle={(← benchDrainUs.get) / benchN}"
    IO.println s!"registryhand|n={benchN}|us={(← benchHandUs.get) / 1000}"
    IO.println s!"registryheld|k={k}|drainUs={drainUs / 1000}"
    return 0

/- **SC16 — selection, racing and priority.**

One invocation of `--runtime-select` reads three clause records. The **selection** clause spawns two
gated computations and a releaser on one carrier, calls `Task.select` in the spawn step before any of
them has run, and records which handle `select` returned, the order the handles became ready, both
values `join` collected, and the loser's own value. The **race** clause spawns a parked loser and a
completing winner and calls `Runtime.Leaf.race`, reading the loser's outcome and final cell value, the log
of steps that ran, and the registry's outstanding-registration count read immediately after `race`
returned and before the loser's gate is released. The **priority** clause preloads the ring and issues
a `.normal` and a `.high` spawn in both orders, reading the label order the carrier served.

Every compared value is a named field of one of the three records; the mode also prints its own
checker's readings on a well-formed trio and on near misses (`selectctl|`), and four measurement rows,
printed and never asserted.

Diagnostic: `lake exe controls --runtime-select`. -/

/-- The `select|` record's fields, in the order the mode prints them. -/
def selectFields : List String :=
  ["left", "right", "winner", "readyOrder", "winnerValue", "loserValue", "joined", "carrier", "runUs"]

/-- The `race|` record's fields, in the order the mode prints them. -/
def raceFields : List String :=
  ["winner", "loser", "loserOutcome", "loserRanOn", "pendingBefore", "pendingAfter", "winnerRan",
   "loserFinal", "runUs"]

/-- The `priority|` record's fields, in the order the mode prints them. -/
def priorityFields : List String :=
  ["k", "normalThenHigh", "highThenNormal", "servedBeforeHigh", "servedBeforeNormal", "runUs"]

/-- SC16-O1 as a detector: the handle that became ready first is the one `select` returned — `winner`
is the first entry of the run's own readiness log — and the two handles are distinct; the affirmative
control, in the same record, is the concrete expectation `winner=h1` with `readyOrder=h1,h0`, so the
relation is not `x == x`; and `select` left the loser running (`loserValue=10`) and `join` collected
both values in list order (`joined=10,20`). Every operand is read from its own named field. -/
def selectOk (rec : String) : Bool :=
  registryShaped rec selectFields &&
  match serviceField rec "left", serviceField rec "right", serviceField rec "winner",
        serviceField rec "readyOrder", serviceField rec "loserValue",
        serviceField rec "joined" with
  | some left, some right, some winner, some readyOrder, some loserValue, some joined =>
      let parts := readyOrder.splitOn ","
      left != right && parts.length == 2 && parts.head? == some winner &&
      winner == "h1" && readyOrder == "h1,h0" &&
      loserValue == "10" && joined == "10,20"
  | _, _, _, _, _, _ => false

/-- SC16-O2 as a detector: a caller awaiting the cancelled loser gets the race's value (`error`),
no step of the loser ran afterwards, the loser's cell holds the cancellation, and its registration
was retired before the loser's gate was released (`pendingAfter=0`). The affirmative control, in the
same record, is `winnerRan=yes` and `pendingBefore != 0` — the loser was parked with a registration
before the race, so `pendingAfter=0` is a change of state, not a reading of zero. -/
def raceOk (rec : String) : Bool :=
  registryShaped rec raceFields &&
  serviceField rec "loserOutcome" == some "error" &&
  serviceField rec "loserRanOn" == some "no" &&
  serviceField rec "loserFinal" == some "error" &&
  serviceNat rec "pendingAfter" == some 0 &&
  serviceField rec "winnerRan" == some "yes" &&
  (match serviceNat rec "pendingBefore" with | some n => n != 0 | none => false)

/-- SC16-O3 as a detector: a `.high` spawn is served before a `.normal` spawn regardless of issue
order (`normalThenHigh=high,normal` and `highThenNormal=high,normal`), with no preloaded ring item
served before the high task and every one served before the normal task. The control, in the same
record, is `k != 0`, so `servedBeforeNormal == k` is not two zero counts; `highThenNormal` is the
issue-order-reversed repeat that would also pass were the argument ignored. -/
def priorityOk (rec : String) : Bool :=
  registryShaped rec priorityFields &&
  serviceField rec "normalThenHigh" == some "high,normal" &&
  serviceField rec "highThenNormal" == some "high,normal" &&
  serviceNat rec "servedBeforeHigh" == some 0 &&
  (match serviceNat rec "k", serviceNat rec "servedBeforeNormal" with
   | some k, some served => k != 0 && served == k
   | _, _ => false)

/-- A well-formed `select|` record, built from the record syntax and the expectation rather than from
the mode's output, so the checker's controls cannot agree with the mode by construction. -/
def selectGoodRec : String :=
  "left=h0|right=h1|winner=h1|readyOrder=h1,h0|winnerValue=20|loserValue=10|joined=10,20|carrier=100|runUs=1"

/-- The staged red: a later handle became ready first, but the list-ordered `select` returned the head. -/
def selectNearListOrder : String := selectGoodRec.replace "winner=h1" "winner=h0"

/-- A well-formed `race|` record, likewise. -/
def raceGoodRec : String :=
  "winner=w|loser=l|loserOutcome=error|loserRanOn=no|pendingBefore=1|pendingAfter=0|winnerRan=yes|loserFinal=error|runUs=1"

/-- The loser ran on after the race returned. -/
def raceNearRanOn : String := raceGoodRec.replace "loserRanOn=no" "loserRanOn=yes"

/-- The loser's registration was not retired at the race. -/
def raceNearPending : String := raceGoodRec.replace "pendingAfter=0" "pendingAfter=1"

/-- A well-formed `priority|` record, likewise. -/
def priorityGoodRec : String :=
  "k=4|normalThenHigh=high,normal|highThenNormal=high,normal|servedBeforeHigh=0|servedBeforeNormal=4|runUs=1"

/-- The priority argument ignored: the ring served the `.normal` spawn issued first. -/
def priorityNearOrder : String :=
  priorityGoodRec.replace "normalThenHigh=high,normal" "normalThenHigh=normal,high"

/-- The mode's own checker readings: `accepted=yes` when the well-formed select/race/priority trio is
accepted, `rejected=yes` when every near miss is rejected, and `variants=4`, the number of near-miss
variants tested. -/
def selectCtlLine : String :=
  "selectctl|accepted=" ++
    (if selectOk selectGoodRec && raceOk raceGoodRec && priorityOk priorityGoodRec then "yes" else "no") ++
  "|rejected=" ++
    (if !(selectOk selectNearListOrder) && !(raceOk raceNearRanOn) &&
        !(raceOk raceNearPending) && !(priorityOk priorityNearOrder) then "yes" else "no") ++
  "|variants=4"

/-- One priority run: preload `k` parked `.normal` computations (each appending `n<i>` on its first
step, then parking), then a fresh `.normal` task labelled `normal` and a fresh `.high` task labelled
`high` (in `issueHighFirst` order). Each first step appends its label to one `Std.Mutex`-guarded list —
the order the carrier served — and the run returns that list once all `k+2` have run. -/
def priorityRun (k : Nat) (issueHighFirst : Bool) : IO (List String) := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let release ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let allServed ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let served ← Std.Mutex.new ([] : List String)
  let count ← IO.mkRef (0 : Nat)
  let servedMod (f : List String → List String) : IO Unit := served.atomically do set (f (← get))
  let record (label : String) : IO Unit := do
    servedMod (fun s => s ++ [label])
    let n ← count.get
    count.set (n + 1)
    if n + 1 == k + 2 then IO.Promise.resolve (.ok ()) allServed
  let parked (label : String) : LeanIn.Task.Async Unit := do
    monadLift (record label)
    let _ ← Runtime.Leaf.awaitPromiseE hooks release
    pure ()
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    for i in List.range k do
      let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.normal (parked s!"n{i}"))
      pure ()
    if issueHighFirst then
      let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.high (parked "high"))
      let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.normal (parked "normal"))
      pure ()
    else
      let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.normal (parked "normal"))
      let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.high (parked "high"))
      pure ()
    let _ ← Runtime.Leaf.awaitPromiseE hooks allServed
    pure ()
  let _ ← Runtime.run e program
  served.atomically get

/-- The label order in which the two fresh priority tasks were served, read from the served list. -/
def servedLabelOrder (ls : List String) : String :=
  String.intercalate "," (ls.filter (fun l => l == "normal" || l == "high"))

/-- How many preloaded ring labels were served before `target`'s first step. The preloaded labels are
the `n<i>` ones; the two fresh labels are excluded. -/
def servedBefore (target : String) (ls : List String) : Nat :=
  ((ls.takeWhile (fun l => l != target)).filter
    (fun l => l != "normal" && l != "high")).length

/-- One `prioritybench` measurement: preload `k` parked `.normal` tasks, issue one fresh spawn in the
named lane, and time the run to its return. Printed and never asserted; it may read a clock. -/
def priorityOne (k : Nat) (high : Bool) : IO Nat := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let release ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let allServed ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let count ← IO.mkRef (0 : Nat)
  let record : IO Unit := do
    let n ← count.get
    count.set (n + 1)
    if n + 1 == k + 1 then IO.Promise.resolve (.ok ()) allServed
  let body : LeanIn.Task.Async Unit := do
    monadLift record
    let _ ← Runtime.Leaf.awaitPromiseE hooks release
    pure ()
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    for _ in List.range k do
      let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.normal body)
      pure ()
    let _ ← monadLift (Runtime.Spawn.spawn e (if high then Runtime.Priority.high else Runtime.Priority.normal) body)
    let _ ← Runtime.Leaf.awaitPromiseE hooks allServed
    pure ()
  let t0 ← IO.monoNanosNow
  let _ ← Runtime.run e program
  let t1 ← IO.monoNanosNow
  return t1 - t0

/-- `prioritybench`: `n` high and `n` normal spawn-to-first-step timings beside a preloaded ring. -/
def priorityBench (k n : Nat) : IO (Nat × Nat) := do
  let mut highNs := 0
  let mut normalNs := 0
  for _ in List.range n do
    highNs := highNs + (← priorityOne k true)
    normalNs := normalNs + (← priorityOne k false)
  return (highNs, normalNs)

/-- A handle whose cell is already resolved, so a benchmark can await it without a scheduling round. The
cell is *built* resolved (`Join.resolved`) rather than resolved later: nothing can have registered on it, so
there is no waiter to deliver and no route for a resolution to name. -/
def resolvedTask {α : Type} (v : α) : IO (LeanIn.Task.Task α) := do
  let cell ← LeanIn.Task.Join.resolved v
  let token ← LeanIn.Task.Cancel.new
  return ⟨cell, token⟩

/-- **SC16 — selection, racing and priority.**

One invocation on one carrier per clause; the records are `select|`, `race|` and `priority|`, followed
by the checker's `selectctl|` and the measurement rows.

Diagnostic: `lake exe controls --runtime-select`. -/
def runtimeSelect : IO UInt32 := do
  let carrier ← IO.getTID
  -- SELECTION
  let selStart ← IO.monoNanosNow
  let selE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let selHooks ← Runtime.Hooks.new
  let g0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let readyLog ← Std.Mutex.new ([] : List String)
  let readyMod (f : List String → List String) : IO Unit := readyLog.atomically do set (f (← get))
  let selWinnerRef ← IO.mkRef (0 : Nat)
  let selWinnerValueRef ← IO.mkRef (0 : Nat)
  let selLoserValueRef ← IO.mkRef (0 : Nat)
  let selJoinedRef ← IO.mkRef ([] : List Nat)
  let selProg : LeanIn.Task.EAsync IO.Error Unit := do
    let h0Body : LeanIn.Task.Async Nat := do
      let _ ← Runtime.Leaf.awaitPromiseE selHooks g0
      monadLift (readyMod (fun s => s ++ ["h0"]))
      return 10
    let h1Body : LeanIn.Task.Async Nat := do
      let _ ← Runtime.Leaf.awaitPromiseE selHooks g1
      monadLift (readyMod (fun s => s ++ ["h1"]))
      monadLift (IO.Promise.resolve (.ok ()) g0 : BaseIO Unit)
      return 20
    let rBody : LeanIn.Task.Async Unit := do
      monadLift (IO.Promise.resolve (.ok ()) g1 : BaseIO Unit)
    let h0 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn h0Body)
    let h1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn h1Body)
    let _hr ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn rBody)
    let (winner, winnerValue) ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.select h0 [h1])
    let loser := if winner == 0 then h1 else h0
    let loserValue ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await loser)
    let joined ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.join [h0, h1])
    selWinnerRef.set winner
    selWinnerValueRef.set winnerValue
    selLoserValueRef.set loserValue
    selJoinedRef.set joined
  match ← Runtime.run selE selProg with
  | .error err => IO.println s!"select|failed={err}"; return 1
  | .ok () =>
    let winner ← selWinnerRef.get
    let winnerValue ← selWinnerValueRef.get
    let loserValue ← selLoserValueRef.get
    let joined ← selJoinedRef.get
    let readyOrder ← readyLog.atomically get
    let selUs := (← IO.monoNanosNow) - selStart
    let winnerLabel := if winner == 0 then "h0" else "h1"
    IO.println s!"select|left=h0|right=h1|winner={winnerLabel}|readyOrder={String.intercalate "," readyOrder}|winnerValue={winnerValue}|loserValue={loserValue}|joined={String.intercalate "," (joined.map toString)}|carrier={carrier}|runUs={selUs / 1000}"
  -- RACE
  let raceStart ← IO.monoNanosNow
  let raceE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let raceHooks ← Runtime.Hooks.new
  let gRel ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let lParked ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let raceLog ← Std.Mutex.new ([] : List String)
  let raceMod (f : List String → List String) : IO Unit := raceLog.atomically do set (f (← get))
  let rWinnerRef ← IO.mkRef (0 : Nat)
  let rPendingBeforeRef ← IO.mkRef (0 : Nat)
  let rPendingAfterRef ← IO.mkRef (0 : Nat)
  let rLoserOutcomeRef ← IO.mkRef "none"
  let rLoserFinalRef ← IO.mkRef "none"
  let raceProg : LeanIn.Task.EAsync IO.Error Unit := do
    let lBody : LeanIn.Task.Async (Except IO.Error Unit) := do
      monadLift (IO.Promise.resolve (.ok ()) lParked : BaseIO Unit)
      monadLift (raceMod (fun s => s ++ ["l-started"]))
      let _ ← Runtime.Leaf.awaitPromiseE raceHooks gRel
      monadLift (raceMod (fun s => s ++ ["l-ran"]))
      return .ok ()
    let wBody : LeanIn.Task.Async (Except IO.Error Unit) := do
      monadLift (raceMod (fun s => s ++ ["w-ran"]))
      return .ok ()
    let hl ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn lBody)
    let hw ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn wBody)
    let _ ← Runtime.Leaf.awaitPromiseE raceHooks lParked
    let pendingBefore ← monadLift (Runtime.pending raceHooks)
    let raceV : Except IO.Error Unit := .error (.userError "sc16")
    let (rwinner, _rv) ← LeanIn.Task.EAsync.ofAsync (Runtime.Leaf.race raceHooks raceV hw [hl])
    let pendingAfter ← monadLift (Runtime.pending raceHooks)
    rWinnerRef.set rwinner
    rPendingBeforeRef.set pendingBefore
    rPendingAfterRef.set pendingAfter
    monadLift (IO.Promise.resolve (.ok ()) gRel : BaseIO Unit)
    let loserOutcome ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hl)
    let loserFinal? ← monadLift (LeanIn.Task.Join.value? hl.cell)
    rLoserOutcomeRef.set (match loserOutcome with | .error _ => "error" | .ok _ => "ok")
    rLoserFinalRef.set (match loserFinal? with
      | some (.error _) => "error" | some (.ok _) => "ok" | none => "none")
  match ← Runtime.run raceE raceProg with
  | .error err => IO.println s!"race|failed={err}"; return 1
  | .ok () =>
    let rwinner ← rWinnerRef.get
    let pendingBefore ← rPendingBeforeRef.get
    let pendingAfter ← rPendingAfterRef.get
    let loserOutcome ← rLoserOutcomeRef.get
    let loserFinal ← rLoserFinalRef.get
    let raceSteps ← raceLog.atomically get
    let raceUs := (← IO.monoNanosNow) - raceStart
    let winnerRan := if raceSteps.contains "w-ran" then "yes" else "no"
    let loserRanOn := if raceSteps.contains "l-ran" then "yes" else "no"
    let winnerLabel := if rwinner == 0 then "w" else "l"
    let loserLabel := if rwinner == 0 then "l" else "w"
    IO.println s!"race|winner={winnerLabel}|loser={loserLabel}|loserOutcome={loserOutcome}|loserRanOn={loserRanOn}|pendingBefore={pendingBefore}|pendingAfter={pendingAfter}|winnerRan={winnerRan}|loserFinal={loserFinal}|runUs={raceUs / 1000}"
  -- PRIORITY
  let prioStart ← IO.monoNanosNow
  let k := 4
  let runA ← priorityRun k false
  let runB ← priorityRun k true
  let normalThenHigh := servedLabelOrder runA
  let highThenNormal := servedLabelOrder runB
  let servedBeforeHigh := servedBefore "high" runA
  let servedBeforeNormal := servedBefore "normal" runB
  let prioUs := (← IO.monoNanosNow) - prioStart
  IO.println s!"priority|k={k}|normalThenHigh={normalThenHigh}|highThenNormal={highThenNormal}|servedBeforeHigh={servedBeforeHigh}|servedBeforeNormal={servedBeforeNormal}|runUs={prioUs / 1000}"
  IO.println selectCtlLine
  -- MEASUREMENT (printed, never asserted): a select's cost against a plain await, a race's cost
  -- against a plain await, the priority order the argument changes, and enqueue-to-first-step.
  let benchN := 2000
  let benchE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let benchHooks ← Runtime.Hooks.new
  let selBenchUs ← IO.mkRef (0 : Nat)
  let selAwaitUs ← IO.mkRef (0 : Nat)
  let raceBenchUs ← IO.mkRef (0 : Nat)
  let raceAwaitUs ← IO.mkRef (0 : Nat)
  let benchProg : LeanIn.Task.EAsync IO.Error Unit := do
    let h ← monadLift (resolvedTask (7 : Nat))
    let h2 ← monadLift (resolvedTask (8 : Nat))
    let t0 ← monadLift (IO.monoNanosNow : IO Nat)
    for _ in List.range benchN do
      let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.select h [h2])
    let t1 ← monadLift (IO.monoNanosNow : IO Nat)
    selBenchUs.set (t1 - t0)
    let t2 ← monadLift (IO.monoNanosNow : IO Nat)
    for _ in List.range benchN do
      let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    let t3 ← monadLift (IO.monoNanosNow : IO Nat)
    selAwaitUs.set (t3 - t2)
    let rw ← monadLift (resolvedTask (.ok () : Except IO.Error Unit))
    let t4 ← monadLift (IO.monoNanosNow : IO Nat)
    for _ in List.range benchN do
      let started ← monadLift (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
      let gate ← monadLift (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
      let lBody : LeanIn.Task.Async (Except IO.Error Unit) := do
        monadLift (IO.Promise.resolve (.ok ()) started : BaseIO Unit)
        let _ ← Runtime.Leaf.awaitPromiseE benchHooks gate
        return .ok ()
      let hl ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn lBody)
      let _ ← Runtime.Leaf.awaitPromiseE benchHooks started
      let _ ← LeanIn.Task.EAsync.ofAsync
        (Runtime.Leaf.race benchHooks (.error (.userError "sc16")) rw [hl])
      pure ()
    let t5 ← monadLift (IO.monoNanosNow : IO Nat)
    raceBenchUs.set (t5 - t4)
    let t6 ← monadLift (IO.monoNanosNow : IO Nat)
    for _ in List.range benchN do
      let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await rw)
    let t7 ← monadLift (IO.monoNanosNow : IO Nat)
    raceAwaitUs.set (t7 - t6)
  let _ ← Runtime.run benchE benchProg
  IO.println s!"selectbench|n={benchN}|selectUs={(← selBenchUs.get) / 1000}|awaitUs={(← selAwaitUs.get) / 1000}"
  IO.println s!"racebench|n={benchN}|raceUs={(← raceBenchUs.get) / 1000}|awaitUs={(← raceAwaitUs.get) / 1000}"
  IO.println s!"priorityorder|k={k}|normalThenHigh={normalThenHigh}|highThenNormal={highThenNormal}|servedBeforeHigh={servedBeforeHigh}|servedBeforeNormal={servedBeforeNormal}"
  let benchK := 4
  let benchRounds := 100
  let (highNs, normalNs) ← priorityBench benchK benchRounds
  IO.println s!"prioritybench|n={benchRounds}|k={benchK}|highUs={highNs / 1000}|normalUs={normalNs / 1000}"
  return 0

-- --- SC17 — the handle, a signal-driven drain, and a harness clock ————————————————————————————————

/-- The `handle|` record's fields, in the order the mode prints them. -/
def handleFields : List String :=
  ["spawnTid", "ranTid", "carrierTid", "readyBefore", "parkedBefore", "readyAfter", "parkedAfter",
   "runUs"]

/-- The `clock|` record's fields, in the order the mode prints them. -/
def clockFields : List String :=
  ["completesAt", "longDeadline", "longOutcome", "longElapsed", "shortDeadline", "shortOutcome",
   "shortElapsed", "pendingAfter", "deadlineAt", "deadlineWinner", "runUs"]

/-- The `signal|` record's fields, in the order the mode prints them. -/
def signalFields : List String :=
  ["signal", "signalSeen", "stopSeen", "handlerCarrier", "acceptedAtStop", "acceptedFinal",
   "offered", "bodyDone", "inFlightAfter", "pendingHooks", "listener", "log", "runUs"]

/-- The `tokens|` record's fields, in the order the mode prints them. -/
def tokensFields : List String :=
  ["sequential", "sequentialDistinct", "contended", "contendedDistinct"]

/-- The `handlectl|` record's fields, in the order the mode prints them. -/
def handleCtlFields : List String := ["accepted", "rejected", "variants"]

/-- The bracketed event log's relation: exactly one of each named event, `accept:1 < stop-observed <
body-echoed < drain-returned` and `stop-observed < offer:2`, and no `accept:2`. A missing, doubled or
misordered event is rejected before any position is compared. -/
def signalLogOk (v : String) : Bool :=
  if !(v.startsWith "[" && v.endsWith "]") then false
  else
    let body := ((v.drop 1).dropEnd 1).toString
    let evs := body.splitOn ","
    let idx (e : String) : Option Nat := evs.findIdx? (· == e)
    let once (e : String) : Bool := (evs.filter (· == e)).length == 1
    once "accept:1" && once "offer:2" && once "stop-observed" && once "body-echoed" &&
      once "drain-returned" && !(evs.contains "accept:2") &&
      (match idx "accept:1", idx "stop-observed", idx "body-echoed", idx "drain-returned",
             idx "offer:2" with
       | some a, some s, some b, some d, some o => a < s && s < b && b < d && s < o
       | _, _, _, _, _ => false)

/-- SC17-O1 as a detector: the spawned work ran on a carrier (`ranTid = carrierTid`) and not on the
thread that spawned it (`ranTid ≠ spawnTid`, `carrierTid ≠ spawnTid`), with the carrier parked when the
foreign spawn arrived (`parkedBefore = 1`, `readyBefore = 0`) and the run returning with nothing held
and nobody parked (`readyAfter = 0`, `parkedAfter = 0`). -/
def handleOk (rec : String) : Bool :=
  registryShaped rec handleFields &&
  match serviceNat rec "spawnTid", serviceNat rec "ranTid", serviceNat rec "carrierTid",
        serviceNat rec "readyBefore", serviceNat rec "parkedBefore", serviceNat rec "readyAfter",
        serviceNat rec "parkedAfter" with
  | some spawnTid, some ranTid, some carrierTid, some rb, some pb, some ra, some pa =>
      ranTid == carrierTid && ranTid != spawnTid && carrierTid != spawnTid &&
        pb == 1 && rb == 0 && ra == 0 && pa == 0
  | _, _, _, _, _, _, _ => false

/-- How an awaited signal result prints. The untyped source resolves `Int` as `legacy:<signum>`;
the typed source resolves `Except IO.Error Int` as `ok:<signum>` or `error:<message>`. The same
viewer serves every public `Runtime.Leaf.awaitSignal` consumer, so a legacy integer is never spelled as
a typed success. -/
private class SignalResultText (α : Type) where
  signalText : α → String

private instance : SignalResultText Int where
  signalText n := s!"legacy:{n}"

private instance : SignalResultText (Except IO.Error Int) where
  signalText
    | .ok n => s!"ok:{n}"
    | .error e => s!"error:{toString e}"

/-- SC17-O2 as a detector: the delivered signal drove the shutdown (`signal = ok:15`, `signalSeen = yes`);
the stop was observed before the second offer; the loop stopped accepting (`acceptedFinal = 1` while
`offered = 2`, no `accept:2`); it had accepted the one offered before the stop (`acceptedAtStop = 1`,
the affirmative control); the connection in flight completed (`bodyDone = yes`, `drain-returned` last);
the drain returned with nothing held or outstanding (`inFlightAfter = 0`, `pendingHooks = 0`); the
handler step ran on a carrier (`handlerCarrier = yes`); and the socket outlived its last use
(`listener` nonempty). The untyped signal result has the legacy representation `legacy:15`; the required typed representation is `ok:15`. -/
def signalOk (rec : String) : Bool :=
  registryShaped rec signalFields &&
  match serviceField rec "signal", serviceField rec "signalSeen", serviceField rec "stopSeen",
        serviceField rec "handlerCarrier", serviceNat rec "acceptedAtStop",
        serviceNat rec "acceptedFinal", serviceNat rec "offered", serviceField rec "bodyDone",
        serviceNat rec "inFlightAfter", serviceNat rec "pendingHooks", serviceField rec "listener",
        serviceField rec "log" with
  | some signal, some signalSeen, some stopSeen, some handlerCarrier, some acceptedAtStop,
    some acceptedFinal, some offered, some bodyDone, some inFlightAfter, some pendingHooks,
    some listener, some log =>
      signal == "ok:15" && signalSeen == "yes" && stopSeen == "yes" && handlerCarrier == "yes" &&
        acceptedAtStop == 1 && acceptedFinal == 1 && offered == 2 && bodyDone == "yes" &&
        inFlightAfter == 0 && pendingHooks == 0 && listener != "" && signalLogOk log
  | _, _, _, _, _, _, _, _, _, _, _, _ => false

/-- SC17-O3 as a detector: the longer deadline did not trip and the harness clock says so
(`longOutcome = some:7`, `longElapsed = completesAt`); the shorter deadline — proved shorter — tripped
(`shortDeadline < completesAt`, `shortOutcome = none`, `shortElapsed = shortDeadline`); the run ended
without advancing to the loser (`pendingAfter = 1`); and a deadline raced against a timer handle is
decided at the stated instant (`deadlineWinner = timer`, `deadlineAt = completesAt`). -/
def clockOk (rec : String) : Bool :=
  registryShaped rec clockFields &&
  match serviceNat rec "completesAt", serviceField rec "longOutcome", serviceNat rec "longElapsed",
        serviceNat rec "shortDeadline", serviceField rec "shortOutcome", serviceNat rec "shortElapsed",
        serviceNat rec "pendingAfter", serviceNat rec "deadlineAt", serviceField rec "deadlineWinner" with
  | some completesAt, some longOutcome, some longElapsed, some shortDeadline, some shortOutcome,
    some shortElapsed, some pendingAfter, some deadlineAt, some deadlineWinner =>
      longOutcome == "some:7" && longElapsed == completesAt &&
        shortDeadline < completesAt && shortOutcome == "none" && shortElapsed == shortDeadline &&
        pendingAfter == 1 && deadlineWinner == "timer" && deadlineAt == completesAt
  | _, _, _, _, _, _, _, _, _ => false

/-- The token-id control as a detector: the sequential reading (`n` distinct ids out of `n`, sound on
any correct allocator) and the contended reading (all ids distinct, sound because the allocator's
read-modify-write is inside a critical section). -/
def tokensOk (rec : String) : Bool :=
  registryShaped rec tokensFields &&
  match serviceNat rec "sequential", serviceNat rec "sequentialDistinct", serviceNat rec "contended",
        serviceNat rec "contendedDistinct" with
  | some seq, some seqD, some con, some conD => seq == seqD && con == conD
  | _, _, _, _ => false

/-- A well-formed `handle|` record, built from the record syntax and the expectation rather than from
the mode's output, so the checker's controls cannot agree with the mode by construction. -/
def handleGoodRec : String :=
  "spawnTid=100|ranTid=200|carrierTid=200|readyBefore=0|parkedBefore=1|readyAfter=0|parkedAfter=0|runUs=1"

/-- The work ran on the calling thread: a `Handle.spawn` that fires its item where it stands. -/
def handleNearCaller : String := handleGoodRec.replace "ranTid=200" "ranTid=100"

/-- A well-formed `clock|` record, likewise. -/
def clockGoodRec : String :=
  "completesAt=30000000|longDeadline=100000000|longOutcome=some:7|longElapsed=30000000|shortDeadline=20000000|shortOutcome=none|shortElapsed=20000000|pendingAfter=1|deadlineAt=30000000|deadlineWinner=timer|runUs=1"

/-- The harness clock never advanced: every timer fired at instant zero. -/
def clockNearElapsed : String := clockGoodRec.replace "longElapsed=30000000" "longElapsed=0"

/-- A well-formed `signal|` record, likewise. -/
def signalGoodRec : String :=
  "signal=ok:15|signalSeen=yes|stopSeen=yes|handlerCarrier=yes|acceptedAtStop=1|acceptedFinal=1|offered=2|bodyDone=yes|inFlightAfter=0|pendingHooks=0|listener=127.0.0.1:1|log=[accept:1,stop-observed,body-echoed,drain-returned,offer:2]|runUs=1"

/-- A connection offered after the stop was accepted. -/
def signalNearAccepted : String := signalGoodRec.replace "acceptedFinal=1" "acceptedFinal=2"

/-- A well-formed `tokens|` record, likewise. -/
def tokensGoodRec : String := "sequential=8|sequentialDistinct=8|contended=8|contendedDistinct=8"

/-- A duplicate token id was handed out. -/
def tokensNearDuplicate : String := tokensGoodRec.replace "sequentialDistinct=8" "sequentialDistinct=7"

/-- The calling OS thread's id, as a natural, for the records that compare tids. -/
def currentTid : IO Nat := do return (← IO.getTID).toNat

/-- The mode's own checker readings: `accepted=yes` when the well-formed record set is accepted,
`rejected=yes` when every near miss is rejected, and `variants=4`, the number of near-miss variants
tested — one per clause plus the token-id control. -/
def handleCtlLine : String :=
  "handlectl|accepted=" ++
    (if handleOk handleGoodRec && signalOk signalGoodRec && clockOk clockGoodRec &&
        tokensOk tokensGoodRec then "yes" else "no") ++
  "|rejected=" ++
    (if !(handleOk handleNearCaller) && !(signalOk signalNearAccepted) &&
        !(clockOk clockNearElapsed) && !(tokensOk tokensNearDuplicate) then "yes" else "no") ++
  "|variants=4"

/-- **SC17 — a handle spawns onto a running executor, a signal stops then drains, and timeouts are read
from a harness clock.**

One invocation prints the `handle|`, `clock|`, `signal|` and `tokens|` records, the mode's own
`handlectl|` checker readings, and three measurement rows printed and never asserted.

Diagnostic: `lake exe controls --runtime-handle [--ready-file PATH]`. -/
def runtimeHandle (readyFile : String) : IO UInt32 := do
  let completesAtMs : Std.Time.Millisecond.Offset := 30
  let longDeadlineMs : Std.Time.Millisecond.Offset := 100
  let shortDeadlineMs : Std.Time.Millisecond.Offset := 20
  let completesAt : Nat := completesAtMs.val.toNat * 1_000_000
  let longDeadline : Nat := longDeadlineMs.val.toNat * 1_000_000
  let shortDeadline : Nat := shortDeadlineMs.val.toNat * 1_000_000
  -- ================= clause one: a handle spawns from a thread that is not a carrier =================
  let hStart ← IO.monoNanosNow
  let e1 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let h1 := Runtime.handle e1
  let gate1 ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let gate1Tok ← LeanIn.Task.Cancel.new
  let carrierTidRef ← IO.mkRef (0 : Nat)
  let prog1 : LeanIn.Task.Async Unit := do
    let tid0 ← monadLift currentTid
    monadLift (carrierTidRef.set tid0 : IO Unit)
    let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨gate1, gate1Tok⟩)
    pure ()
  let carrier1 ← IO.asTask (Runtime.run e1 prog1) _root_.Task.Priority.dedicated
  let mut parkedBefore := 0
  let mut readyBefore := 0
  let mut sawParked := false
  let mut pSpins := 0
  while !sawParked && pSpins < 200000 do
    let m ← Runtime.Handle.metrics h1
    if m.parked == 1 && m.ready == 0 then
      parkedBefore := m.parked
      readyBefore := m.ready
      sawParked := true
    else
      IO.sleep 1
      pSpins := pSpins + 1
  let spawnTid ← currentTid
  let carrierTid ← carrierTidRef.get
  let ranTidRef ← IO.mkRef (0 : Nat)
  let spawned1 : LeanIn.Task.Async Unit := do
    let tid0 ← monadLift currentTid
    monadLift (ranTidRef.set tid0 : IO Unit)
    let push ← LeanIn.Task.Async.push
    monadLift (LeanIn.Task.Join.resolve gate1 push () : IO Unit)
  let _ ← Runtime.Handle.spawn h1 Runtime.Priority.normal spawned1
  let _ ← IO.wait carrier1
  let ranTid ← ranTidRef.get
  let m1 ← Runtime.Handle.metrics h1
  let hUs := (← IO.monoNanosNow) - hStart
  IO.println s!"handle|spawnTid={spawnTid}|ranTid={ranTid}|carrierTid={carrierTid}|readyBefore={readyBefore}|parkedBefore={parkedBefore}|readyAfter={m1.ready}|parkedAfter={m1.parked}|runUs={hUs / 1000}"
  -- ================= clause three: a timeout at a stated instant, read from the harness clock =================
  let cStart ← IO.monoNanosNow
  let e3 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hcA ← Runtime.HarnessClock.new
  let cA := Runtime.HarnessClock.clock hcA
  let beforeA ← Runtime.HarnessClock.now hcA
  let longOutcome ← Runtime.runVirtual hcA e3
    (Runtime.Time.withTimeout cA longDeadlineMs (do Runtime.Time.sleep cA completesAtMs; pure (7 : Nat)))
  let afterA ← Runtime.HarnessClock.now hcA
  let longElapsed := afterA - beforeA
  let hcB ← Runtime.HarnessClock.new
  let cB := Runtime.HarnessClock.clock hcB
  let beforeB ← Runtime.HarnessClock.now hcB
  let shortOutcome ← Runtime.runVirtual hcB e3
    (Runtime.Time.withTimeout cB shortDeadlineMs (do Runtime.Time.sleep cB completesAtMs; pure (7 : Nat)))
  let afterB ← Runtime.HarnessClock.now hcB
  let shortElapsed := afterB - beforeB
  let pendingAfter ← Runtime.HarnessClock.pending hcB
  let hcC ← Runtime.HarnessClock.new
  let cC := Runtime.HarnessClock.clock hcC
  let hooks3 ← Runtime.Hooks.new
  let gate3 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let deadlineAtRef ← IO.mkRef (0 : Nat)
  let deadlineWinnerRef ← IO.mkRef "timer"
  let arm3 : LeanIn.Task.EAsync IO.Error Unit := do
    let timerH ← monadLift (Runtime.Spawn.spawn e3 Runtime.Priority.normal (Runtime.Time.sleep cC completesAtMs))
    let reqBody : LeanIn.Task.Async Unit := do
      let _ ← Runtime.Leaf.awaitPromiseE hooks3 gate3
      pure ()
    let reqH ← monadLift (Runtime.Spawn.spawn e3 Runtime.Priority.normal reqBody)
    let (i, _v) ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.select timerH [reqH])
    let dt ← monadLift (Runtime.HarnessClock.now hcC)
    monadLift (deadlineAtRef.set dt : IO Unit)
    monadLift (deadlineWinnerRef.set (if i == 0 then "timer" else "request") : IO Unit)
    pure ()
  let _ ← Runtime.runVirtual hcC e3 arm3
  let deadlineAt ← deadlineAtRef.get
  let deadlineWinner ← deadlineWinnerRef.get
  let cUs := (← IO.monoNanosNow) - cStart
  let longStr := match longOutcome with | some v => s!"some:{v}" | none => "none"
  let shortStr := match shortOutcome with | some v => s!"some:{v}" | none => "none"
  IO.println s!"clock|completesAt={completesAt}|longDeadline={longDeadline}|longOutcome={longStr}|longElapsed={longElapsed}|shortDeadline={shortDeadline}|shortOutcome={shortStr}|shortElapsed={shortElapsed}|pendingAfter={pendingAfter}|deadlineAt={deadlineAt}|deadlineWinner={deadlineWinner}|runUs={cUs / 1000}"
  -- ================= clause two: a registered signal stops accepting, then drains =================
  let sStart ← IO.monoNanosNow
  let hooks2 ← Runtime.Hooks.new
  let e2 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let h2 := Runtime.handle e2
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let acceptedMu ← Std.Mutex.new (0 : Nat)
  let logMu ← Std.Mutex.new ([] : List String)
  let bodyDoneMu ← Std.Mutex.new false
  let acceptedAtStopRef ← IO.mkRef (0 : Nat)
  let stopSeenRef ← IO.mkRef false
  let signalValRef ← IO.mkRef ("" : String)
  let carrierTid2Ref ← IO.mkRef (0 : Nat)
  let handlerTidRef ← IO.mkRef (0 : Nat)
  let stopAtRef ← IO.mkRef (0 : Nat)
  let drainAtRef ← IO.mkRef (0 : Nat)
  let gate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let stopP ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let addrRef ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let payload : ByteArray := "sc17-signal".toUTF8
  let logMod (f : List String → List String) : IO Unit := logMu.atomically do set (f (← get))
  let bump : IO Unit := acceptedMu.atomically do set ((← get) + 1)
  let readAccepted : IO Nat := acceptedMu.atomically get
  let body (c : Runtime.Conn) : LeanIn.Task.EAsync IO.Error Unit := do
    monadLift (bump : IO Unit)
    monadLift (logMod (fun s => s ++ ["accept:1"]) : IO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks2 gate
    let _ ← Runtime.Conn.send c hooks2 payload
    let _ ← Runtime.Conn.shutdown c hooks2
    monadLift (logMod (fun s => s ++ ["body-echoed"]) : IO Unit)
    monadLift (bodyDoneMu.atomically do set true : IO Unit)
  let prog2 : LeanIn.Task.EAsync IO.Error Unit := do
    let cTid ← monadLift currentTid
    monadLift (carrierTid2Ref.set cTid : IO Unit)
    let sa ← monadLift (Runtime.Listener.sockName l)
    monadLift (addrRef.set (some sa) : IO Unit)
    let loopH ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.spawn (Runtime.serveUntilStopped hooks2 e2 l 1 body []))
    let sig ← LeanIn.Task.EAsync.ofAsync (Runtime.Leaf.awaitSignal hooks2 .sigterm false)
    let hTid ← monadLift currentTid
    monadLift (handlerTidRef.set hTid : IO Unit)
    monadLift (signalValRef.set (SignalResultText.signalText sig) : IO Unit)
    monadLift (logMod (fun s => s ++ ["stop-observed"]) : IO Unit)
    monadLift (stopSeenRef.set true : IO Unit)
    monadLift (h2.stop : IO Unit)
    let now0 ← monadLift (IO.monoNanosNow : IO Nat)
    monadLift (stopAtRef.set now0 : IO Unit)
    let acc0 ← monadLift readAccepted
    monadLift (acceptedAtStopRef.set acc0 : IO Unit)
    monadLift (IO.Promise.resolve (.ok ()) gate : BaseIO Unit)
    monadLift (IO.Promise.resolve (.ok ()) stopP : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await loopH)
    let now1 ← monadLift (IO.monoNanosNow : IO Nat)
    monadLift (drainAtRef.set now1 : IO Unit)
    monadLift (logMod (fun s => s ++ ["drain-returned"]) : IO Unit)
  let server2 ← IO.asTask (Runtime.run e2 prog2) _root_.Task.Priority.dedicated
  let addr ← do
    let mut a : Option Std.Net.SocketAddress := none
    let mut aSpins := 0
    while a.isNone && aSpins < 200000 do
      a ← addrRef.get
      if a.isNone then IO.sleep 1; aSpins := aSpins + 1
    pure (a.getD (Runtime.loopback 0))
  let socks ← IO.mkRef ([] : List Std.Async.TCP.Socket.Client)
  let offeredRef ← IO.mkRef (0 : Nat)
  let first ← Std.Async.Async.block do
    let c ← Std.Async.TCP.Socket.Client.mk
    c.connect addr
    c.send payload
    return c
  socks.set [first]
  offeredRef.modify (· + 1)
  let mut firstSeen := false
  let mut fSpins := 0
  while !firstSeen && fSpins < 200000 do
    let acc ← acceptedMu.atomically get
    let st ← IO.getTaskState server2
    if acc >= 1 || st == .finished then firstSeen := true
    else IO.sleep 1; fSpins := fSpins + 1
  if readyFile != "" then
    IO.FS.writeFile readyFile (toString (← IO.Process.getPID))
  let mut stopObserved := false
  let mut bSpins := 0
  while !stopObserved && bSpins < 600000 do
    if ← IO.Promise.isResolved stopP then stopObserved := true
    else IO.sleep 1; bSpins := bSpins + 1
  let second ← Std.Async.Async.block do
    let c ← Std.Async.TCP.Socket.Client.mk
    c.connect addr
    c.send payload
    c.shutdown
    return c
  socks.modify (· ++ [second])
  offeredRef.modify (· + 1)
  logMod (fun s => s ++ ["offer:2"])
  let outcome2 ← IO.wait server2
  let acceptedFinal ← acceptedMu.atomically get
  let offered ← offeredRef.get
  let bodyDone ← bodyDoneMu.atomically get
  let (inFlightAfter, _) ← e2.observe
  let pendingHooks ← Runtime.pending hooks2
  let stillBound ← Runtime.Listener.sockName l
  let log ← logMu.atomically get
  let signalVal ← signalValRef.get
  let carrierTid2 ← carrierTid2Ref.get
  let handlerTid ← handlerTidRef.get
  let acceptedAtStop ← acceptedAtStopRef.get
  let stopSeen ← stopSeenRef.get
  let sUs := (← IO.monoNanosNow) - sStart
  let stopToDrain := (← drainAtRef.get) - (← stopAtRef.get)
  let _keep := (← socks.get)
  let signalSeen := if signalVal == "ok:15" then "yes" else "no"
  let stopSeenStr := if stopSeen then "yes" else "no"
  let handlerCarrier := if handlerTid == carrierTid2 then "yes" else "no"
  let bodyDoneStr := if bodyDone then "yes" else "no"
  IO.println s!"signal|signal={signalVal}|signalSeen={signalSeen}|stopSeen={stopSeenStr}|handlerCarrier={handlerCarrier}|acceptedAtStop={acceptedAtStop}|acceptedFinal={acceptedFinal}|offered={offered}|bodyDone={bodyDoneStr}|inFlightAfter={inFlightAfter}|pendingHooks={pendingHooks}|listener={stillBound}|log=[{String.intercalate "," log}]|runUs={sUs / 1000}"
  IO.println s!"signaldrain|pollMs=1|stopToDrainUs={stopToDrain / 1000}|accepted={acceptedFinal}|offered={offered}"
  match outcome2 with
  | .error err => IO.println s!"signalerr|run={err}"
  | .ok (.error err) => IO.println s!"signalerr|program={err}"
  | .ok (.ok ()) => pure ()
  -- ================= the token-id control =================
  let tokensE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let tokensH := Runtime.handle tokensE
  let seqN := 64
  let mut seqIds : List Nat := []
  for _ in List.range seqN do
    let t ← Runtime.Handle.spawn tokensH Runtime.Priority.normal (pure () : LeanIn.Task.Async Unit)
    seqIds := t.token.id :: seqIds
  let sequential := seqIds.length
  let sequentialDistinct := seqIds.eraseDups.length
  let contN := 64
  let collectIds (k : Nat) : IO (List Nat) := do
    let mut ids : List Nat := []
    for _ in List.range k do
      let t ← Runtime.Handle.spawn tokensH Runtime.Priority.normal (pure () : LeanIn.Task.Async Unit)
      ids := t.token.id :: ids
    return ids
  let ta ← IO.asTask (collectIds contN) _root_.Task.Priority.dedicated
  let tb ← IO.asTask (collectIds contN) _root_.Task.Priority.dedicated
  let ra ← IO.wait ta
  let rb ← IO.wait tb
  let ca := match ra with | .ok ids => ids | .error _ => ([] : List Nat)
  let cb := match rb with | .ok ids => ids | .error _ => ([] : List Nat)
  let contendedIds := ca ++ cb
  let contended := contendedIds.length
  let contendedDistinct := contendedIds.eraseDups.length
  IO.println s!"tokens|sequential={sequential}|sequentialDistinct={sequentialDistinct}|contended={contended}|contendedDistinct={contendedDistinct}"
  -- ================= measurement rows, printed and never asserted =================
  let benchN := 200
  let hbE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hbH := Runtime.handle hbE
  let hbGate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let hbTok ← LeanIn.Task.Cancel.new
  let hbProg : LeanIn.Task.Async Unit := do
    let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨hbGate, hbTok⟩)
    pure ()
  let hbCarrier ← IO.asTask (Runtime.run hbE hbProg) _root_.Task.Priority.dedicated
  let mut hbParked := false
  let mut hbSpins := 0
  while !hbParked && hbSpins < 200000 do
    let m ← Runtime.Handle.metrics hbH
    if m.parked == 1 then hbParked := true else IO.sleep 1; hbSpins := hbSpins + 1
  let hbT0 ← IO.monoNanosNow
  for _ in List.range benchN do
    let _ ← Runtime.Handle.spawn hbH Runtime.Priority.normal (pure () : LeanIn.Task.Async Unit)
  let hbT1 ← IO.monoNanosNow
  -- The resolution is made by this thread, which is not a carrier: the shared route is the one it can take,
  -- and its push unparks the parked driver under the shared cell's own lock.
  LeanIn.Task.Join.resolve hbGate (Runtime.sharedPush hbE) ()
  let _ ← IO.wait hbCarrier
  let spawnUs := (hbT1 - hbT0) / benchN / 1000
  let hbE2 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hbProg2 : LeanIn.Task.Async Nat := do
    let t0 ← monadLift (IO.monoNanosNow : IO Nat)
    for _ in List.range benchN do
      let _ ← monadLift (Runtime.Spawn.spawn hbE2 Runtime.Priority.normal (pure () : LeanIn.Task.Async Unit))
      pure ()
    let t1 ← monadLift (IO.monoNanosNow : IO Nat)
    return t1 - t0
  let enqNs ← Runtime.run hbE2 hbProg2
  let wakeUs := enqNs / benchN / 1000
  IO.println s!"handlebench|n={benchN}|spawnUs={spawnUs}|wakeUs={wakeUs}"
  let mcN := 10000
  let plainE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let meteredE ← Runtime.Executor.newMetered 256 1
  let mcRun : Sched.Executor LeanIn.Task.Item 256 → Nat → IO Nat := fun e n => do
    let hooks ← Runtime.Hooks.new
    let done ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let cnt ← Std.Mutex.new (0 : Nat)
    let bump : IO Nat := cnt.atomically do
      let k ← get
      set (k + 1)
      return k
    let body : LeanIn.Task.Async Unit := do
      let c ← monadLift bump
      if c + 1 == n then monadLift (IO.Promise.resolve (.ok ()) done : BaseIO Unit)
      pure ()
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      for _ in List.range n do
        let _ ← monadLift (Runtime.Spawn.spawn e Runtime.Priority.normal body)
        pure ()
      let _ ← Runtime.Leaf.awaitPromiseE hooks done
      pure ()
    let t0 ← IO.monoNanosNow
    let _ ← Runtime.run e prog
    return (← IO.monoNanosNow) - t0
  let mcRounds := 5
  let mut plainMin := 0
  let mut plainMax := 0
  let mut meteredMin := 0
  let mut meteredMax := 0
  for r in List.range mcRounds do
    -- Both arms run the same program at the same item count, on executors built the same way except that one is
    -- metered; the order alternates so a drift across the invocation cannot be read as the metering, and each
    -- arm's reading is its minimum over the rounds.
    let (mNs, pNs) ←
      if r % 2 == 0 then do
        let m ← mcRun meteredE mcN
        let p ← mcRun plainE mcN
        pure (m, p)
      else do
        let p ← mcRun plainE mcN
        let m ← mcRun meteredE mcN
        pure (m, p)
    if r == 0 then
      plainMin := pNs; plainMax := pNs; meteredMin := mNs; meteredMax := mNs
    else
      plainMin := Nat.min plainMin pNs; plainMax := Nat.max plainMax pNs
      meteredMin := Nat.min meteredMin mNs; meteredMax := Nat.max meteredMax mNs
  IO.println s!"metricscost|n={mcN}|rounds={mcRounds}|meteredUs={meteredMin / 1000}|plainUs={plainMin / 1000}|meteredMaxUs={meteredMax / 1000}|plainMaxUs={plainMax / 1000}"
  IO.println handleCtlLine
  return 0

/-- The `carriers|` record's fields, in the order the mode prints them. -/
def carriersFields : List String :=
  ["carriers", "p", "carrierTids", "ranTids", "distinctCarriers", "carrierCount1", "chainCarriers", "parkedBefore",
   "readyBefore", "ranTid", "spawnTid", "inWorkerTids", "wokeRounds", "ran1", "ran2", "parkedAfter",
   "readyAfter", "inFlightAfter", "pendingHooks", "scaleN", "remaining", "runUs"]

/-- The `steal|` record's fields, in the order the mode prints them. -/
def stealFields : List String :=
  ["victimRingBefore", "victimSlotBefore", "stolen", "victimRingAfter", "victimSlotAfter", "stolenFromEmpty",
   "emptyVictimRingBefore", "slotStolen", "slotVictimSlotBefore", "thiefRingAfter", "thiefSlotAfter", "thiefTid", "victimTid"]

/-- SC18-O1 and SC18-O3 as one detector: work spread over more than one of the *started* carriers, the same
detector reading exactly one on the `P = 1` arm, the chain's `chainCarriers` bound by its own named field and
compared in no clause, every carrier parked with nothing ready before a push from a thread that is not a
carrier, both pushes running on a carrier rather than
on the spawning thread, and the drain leaving nothing held. Every operand is read from its own named field.

The record's `carriers` field — the number of carriers the entry actually started, `Carriers.count` — is
shape-checked but is deliberately **not** one of O1's bindings: under the staged entry it reads `0`, and what
makes O1 fail is the relation `ranTids ⊆ carrierTids` (the caller's tid is in `ranTids` and `carrierTids` is
empty), not this count. -/
def carriersOk (rec : String) : Bool :=
  registryShaped rec carriersFields &&
  match serviceNat rec "p", serviceNat rec "distinctCarriers", serviceNat rec "carrierCount1",
        serviceNat rec "chainCarriers", serviceNat rec "parkedBefore", serviceNat rec "readyBefore",
        serviceNat rec "wokeRounds", serviceNat rec "parkedAfter", serviceNat rec "readyAfter",
        serviceNat rec "inFlightAfter", serviceNat rec "pendingHooks", serviceNat rec "scaleN",
        serviceNat rec "remaining", serviceNat rec "ranTid", serviceNat rec "spawnTid",
        serviceField rec "inWorkerTids", serviceField rec "ran1", serviceField rec "ran2",
        serviceIds rec "ranTids", serviceIds rec "carrierTids" with
  | some p, some dc, some cc1, some _chain, some pb, some rb, some _, some _, some _, some ifa, some pend,
    some sn, some rem, some ranTid, some spawnTid, some inw, some ran1, some ran2, some ranTids,
    some carrierTids =>
      dc ≥ 2 && cc1 == 1 && pb == p && rb == 0 && inw == "yes" &&
      ran1 == "yes" && ran2 == "yes" && ranTid ≠ spawnTid &&
      ranTids.all (fun t => carrierTids.contains t) &&
      ifa == 0 && pend == 0 && sn == 100000 && rem == 0
  | _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _ => false

/-- SC18-O2 as a detector: the thief took exactly one item, from the victim's ring — one fewer there, and the
slot-only victim's slot read the same before and after — with the same call reading zero on an empty victim,
and `slotStolen` reading `no` while the slot-only victim's slot was occupied (`slotVictimSlotBefore = some`), so
the `no` cannot be vacuous. Every operand is read from its own named field. -/
def stealOk (rec : String) : Bool :=
  registryShaped rec stealFields &&
  match serviceNat rec "victimRingBefore", serviceNat rec "stolen", serviceNat rec "victimRingAfter",
        serviceNat rec "stolenFromEmpty", serviceNat rec "emptyVictimRingBefore",
        serviceNat rec "thiefRingAfter",
        serviceField rec "victimSlotBefore", serviceField rec "victimSlotAfter",
        serviceField rec "thiefSlotAfter", serviceField rec "slotStolen",
        serviceField rec "slotVictimSlotBefore" with
  | some vb, some stolen, some va, some sfe, some evb, some tra, some vsb, some vsa, some tsa, some ss,
    some svsb =>
      vb ≥ 1 && stolen == 1 && va + 1 == vb && sfe == 0 && evb == 0 && tra == 0 &&
      vsa == vsb && tsa == "-" && ss == "no" && svsb == "some"
  | _, _, _, _, _, _, _, _, _, _, _ => false

/-- A well-formed `carriers|` record, built from the record syntax and the expectation rather than from the
mode's output, so the detector's controls cannot agree with the mode by construction. -/
def carriersGoodRec : String :=
  "carriers=4|p=4|carrierTids=[10,11,12,13]|ranTids=[10,11]|distinctCarriers=2|carrierCount1=1|chainCarriers=1|parkedBefore=4|readyBefore=0|ranTid=10|spawnTid=9|inWorkerTids=yes|wokeRounds=3|ran1=yes|ran2=yes|parkedAfter=0|readyAfter=0|inFlightAfter=0|pendingHooks=0|scaleN=100000|remaining=0|runUs=1"

/-- The work ran on the calling thread: a push that fires its item where it stands. -/
def carriersNearCaller : String := carriersGoodRec.replace "ranTid=10|" "ranTid=9|"

/-- A chain observed across carriers: the structural half of the chain condition. -/
def carriersNearChain : String := carriersGoodRec.replace "chainCarriers=1" "chainCarriers=2"

/-- A well-formed `steal|` record, likewise. -/
def stealGoodRec : String :=
  "victimRingBefore=200|victimSlotBefore=-|stolen=1|victimRingAfter=199|victimSlotAfter=-|stolenFromEmpty=0|emptyVictimRingBefore=0|slotStolen=no|slotVictimSlotBefore=some|thiefRingAfter=0|thiefSlotAfter=-|thiefTid=9|victimTid=9"

/-- A thief that kept a batch: the ring lost two while the take is counted once. -/
def stealNearBatch : String :=
  stealGoodRec.replace "victimRingAfter=199" "victimRingAfter=198"

/-- The slot-only victim's slot was cleared by the call: the shape a slot-taking thief produces. -/
def stealNearSlot : String := stealGoodRec.replace "slotStolen=no" "slotStolen=yes"

/-- The mode's own checker readings: the accepted set is three records rather than a pair — the well-formed
pair plus the chain record, which the route rebinding makes an acceptance rather than a near miss — each
remaining near miss is rejected, and `variants` is derived as `near.length`, the number of near-miss variants
exercised: the caller, clause two's batch, and the slot-cleared record.

**A description, not evidence.** The mode evaluates its own `carriersOk`/`stealOk` on records it constructs
so that they pass by construction, so this line states *what the fixture is expected to exercise*; it is not a
reading of the system and nothing takes it for one. The authority for the near-miss rejections is the shell
fixture's own exercises (`tests/executor-contract.sh`, whose `setup_error` paths reject each near miss), and
`check_sc18` re-derives the same accept/reject decisions from the record syntax independently. The `sendctl|`
line is likewise a description: `unmarkedPushes` is printed as the constant `0` the marked path makes true,
and the marker's real enforcement is the compile (an unmarked push does not elaborate), not this line. -/
def carriersCtlLine : String :=
  let good := [carriersOk carriersGoodRec, stealOk stealGoodRec, carriersOk carriersNearChain]
  let near := [carriersOk carriersNearCaller, stealOk stealNearBatch, stealOk stealNearSlot]
  "carriersctl|accepted=" ++ (if good.all id then "yes" else "no") ++
  "|rejected=" ++ (if near.all (fun b => !b) then "yes" else "no") ++
  "|variants=" ++ toString near.length

/-- The box's logical core count, read for the batch row so that oversubscription at the widest arm is
visible rather than mysterious: the native pool's own width is a configuration, and a `ratio` that reverses
at the widest arm on a box narrower than that width is a property of the box and not of the queue. A box
without `/proc/cpuinfo` reports `0`, which the row prints as `-`. -/
def boxCores : IO Nat := do
  try
    let s ← IO.FS.readFile "/proc/cpuinfo"
    let mut n := 0
    for l in s.splitOn "\n" do
      if String.startsWith l "processor" then n := n + 1
    return n
  catch _ => return 0

/-- **SC18 — the carriers, the thief, and a wake from a thread that is not a carrier.**

Three clauses over one invocation, each with its affirmative control in the same run. Clause one: the mode
calls the multi-carrier entry `Runtime.runCarriers e p program` — one shape — and the mode's own thread, which
is **not** a carrier, waits on the program's cell; the detector compares the tids that ran with the carriers'
own recorded tids, and the same program and detector at `P = 1` is the affirmative control that reads a single
carrier. Clause two:
this thread drives one public steal against a victim whose ring holds and reads that victim's ring and slot
around it, with an empty victim and a slot-only victim as the controls. Clause three: with every carrier parked and
nothing ready, this thread pushes through the capability an off-carrier thread gets and the pushed computation
runs on a carrier; a second push shows one wake is not a single-shot accident, and the drain leaves nothing
held. The scale arm is the same wake at `n = 100000`.

The steal record's ring and slot fields describe the ring victim, its `stolen`/`stolenFromEmpty` the two calls
against the ring victim and the empty worker, `slotStolen` the call against the slot-only victim — computed from
that victim's slot occupancy before and after, and `no` exactly when the slot was occupied and is still occupied
after, which `slotVictimSlotBefore` records — and `thiefRingAfter`/`thiefSlotAfter` the thief's own pool after
the steal, so a thief that took more from a ring than the take it counted is readable there. `thiefTid` is this
thread's — it drove the steal — and `victimTid` is the same thread's, because the prelude drove the victim's own
worker on it and no carrier has run there.

Every wait is a round count bounded by `--bound` — no assertion reads a clock, and `runUs` is printed and
never asserted. The three rows are the measurement conditions and are printed rather than asserted as well:
a timing assertion is a flake with a schedule.

Diagnostic: `lake exe controls --runtime-carriers [--workers P] [--bound N]`. -/
def runtimeCarriers (p bound : Nat) : IO UInt32 := do
  let p := max 1 p
  let runStart ← IO.monoNanosNow
  let spawnTid ← IO.getTID
  let n := 2048
  let scaleN := 100000
  let tidsText (ts : List UInt64) : String :=
    "[" ++ String.intercalate "," (ts.map toString) ++ "]"
  let slotText (s : Option Nat) : String :=
    match s with
    | some _ => "some"
    | none   => "-"
  let awaitRounds (j : LeanIn.Task.Join Unit) : IO (Bool × Nat) := do
    let mut seen := false
    let mut rounds := 0
    while !seen && rounds < bound do
      seen := (← LeanIn.Task.Join.value? j).isSome
      if !seen then rounds := rounds + 1
    return (seen, rounds)
  -- Progress on stderr, one line per stage with the milliseconds since the run began: this mode's arms are
  -- long — the shared list's cost at `scaleN` is the row's own subject — and a reader of a slow run should be
  -- able to see which stage it is in without the records being polluted.
  let stage (name : String) : IO Unit := do
    let now ← IO.monoNanosNow
    IO.eprintln s!"SC18 stage {name} at {(now - runStart) / 1000000}ms"
  -- `fanOutPush` runs a program on `workers` carriers with no driver: the carriers are started, the program is
  -- pushed through the off-carrier capability — the shared list, the one queue a thread that is not a carrier
  -- can reach — and the cell it resolves is awaited by a bounded round count, then the carriers are stopped and
  -- joined. It is the shape the *unasserted rows* use: no caller-side loop drives the program, so every step
  -- runs on a carrier and the completion is awaited by a bounded round count rather than by a park. Clause one
  -- reads the parallel entry itself, not this.
  let fanOutPush (e : Runtime.Executor 256) (workers : Nat) (cell : LeanIn.Task.Join Unit)
      (prog : LeanIn.Task.Async Unit) : IO Unit := do
    let c ← Runtime.startCarriers e workers
    let _ ← Runtime.Handle.spawn (Runtime.handle e) Runtime.Priority.normal prog
    let _ ← awaitRounds cell
    c.stop
    c.join

  -- ============ clause one: the work is spread over the carriers ============
  -- The one shape is the multi-carrier entry, `Runtime.runCarriers e p program`: it starts the `p` carriers
  -- and submits the program's root to the shared inject, and the mode's own thread — which is **not** a
  -- carrier — waits on the program's cell. The detector compares the tids that ran with the carriers' own
  -- recorded tids, and the affirmative control is the same program at `P = 1`, which reads a single carrier.
  let parallelArm (workers : Nat) : IO (Nat × List UInt64 × List UInt64 × Nat) := do
    let e ← Runtime.Executor.newMetered 256 workers
    let h := Runtime.handle e
    -- the tid log and the completion count are written by items that run on the carriers, so both are
    -- `Std.Mutex`-guarded rather than a cell several threads would read and write unguarded
    let ran ← Std.Mutex.new ([] : List UInt64)
    let done ← Std.Mutex.new (0 : Nat)
    let all ← LeanIn.Task.Join.new (α := Unit)
    let fin ← LeanIn.Task.Join.new (α := Unit)
    let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
      ran.atomically do set ((← get) ++ [← IO.getTID])
      let k ← done.atomically do let k ← get; set (k + 1); return k
      if k + 1 == n then
        -- The body's step runs on a carrier it cannot name, and the waiter it wakes is parked: the shared
        -- route is the one any thread may take, and its push unparks under the shared cell's own lock.
        LeanIn.Task.Join.resolve all (Runtime.sharedPush e) ()
      else pure ()
    let root : LeanIn.Task.Async Unit := do
      LeanIn.Task.Async.ofIO do
        for _ in List.range n do
          let _ ← Runtime.Handle.spawn h Runtime.Priority.normal body
      let token ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      LeanIn.Task.Async.await ⟨all, token⟩
      let push ← LeanIn.Task.Async.push
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve fin push ())
    let (c, _) ← Runtime.runCarriers e workers root
    -- how many carriers the entry actually started: `Carriers.count` reads the thread array, so it is `0`
    -- under the staged entry (no carriers) and `workers` under the fixed one. Read before `stop`/`join`,
    -- which do not change the array.
    let started := c.count
    c.stop
    c.join
    -- the carriers recorded their own tids as they started, and the runtime's own counters say what they fired
    let counters := (← e.metrics).getD []
    let tids := counters.filterMap (fun cc => if cc.tid == 0 then none else some cc.tid)
    let marked := (counters.map (fun cc => cc.fired)).sum
    return (started, tids, ← ran.atomically do return (← get), marked)
  let (carriersStarted, carrierTids, ranTids, marked) ← parallelArm p
  stage "clause one, P carriers"
  let distinctCarriers := (distinctOf ranTids).length
  let (_, _, ranTids1, _) ← parallelArm 1
  stage "clause one, P = 1 control"
  let carrierCount1 := (distinctOf ranTids1).length

  -- ============ clause three: a push from this thread wakes a parked carrier ============
  let e3 ← Runtime.Executor.newMetered 256 p
  let h3 := Runtime.handle e3
  let hooks3 ← Runtime.Hooks.new
  let c3 ← Runtime.startCarriers e3 p
  stage "clause three, carriers started"
  let ran1Tids ← Std.Mutex.new ([] : List UInt64)
  let ran2Tids ← Std.Mutex.new ([] : List UInt64)
  -- every carrier parked and nothing ready: the state a push is the waking event for
  let mut parkedBefore := 0
  let mut readyBefore := 0
  let mut parkedRounds := 0
  while (parkedBefore ≠ p || readyBefore ≠ 0) && parkedRounds < bound do
    let m ← Runtime.Handle.metrics h3
    parkedBefore := m.parked
    readyBefore := m.ready
    parkedRounds := parkedRounds + 1
  let first ← LeanIn.Task.Join.new (α := Unit)
  let _ ← Runtime.Handle.spawn h3 Runtime.Priority.normal (LeanIn.Task.Async.ofIO do
    ran1Tids.atomically do set ((← get) ++ [← IO.getTID])
    LeanIn.Task.Join.resolve first (Runtime.sharedPush e3) ())
  let (_, wokeRounds) ← awaitRounds first
  let second ← LeanIn.Task.Join.new (α := Unit)
  let _ ← Runtime.Handle.spawn h3 Runtime.Priority.normal (LeanIn.Task.Async.ofIO do
    ran2Tids.atomically do set ((← get) ++ [← IO.getTID])
    LeanIn.Task.Join.resolve second (Runtime.sharedPush e3) ())
  let _ ← awaitRounds second
  let m3 ← Runtime.Handle.metrics h3
  let parkedAfter := m3.parked
  let readyAfter := m3.ready
  c3.stop
  c3.join
  stage "clause three, drained"
  -- the carriers' own tids, read after the join: a carrier records its id before it enters the loop, and the
  -- read is after the threads have exited, so what the pushed work ran on is compared against a complete set
  let carrierTids3 ← c3.tids
  let (inFlightAfter, _) ← e3.observe
  let pendingHooks ← Runtime.pending hooks3
  let ranTidList ← ran1Tids.atomically do return (← get)
  let ran2List ← ran2Tids.atomically do return (← get)
  let ran3 := ranTidList ++ ran2List
  let ranTid := match ran3 with
    | t :: _ => toString t
    | []     => "-"
  let inWorkerTids :=
    if !ran3.isEmpty && ran3.all (fun t => carrierTids3.contains t) then "yes" else "no"

  -- ============ the scale arm: the same wake at n = 100000 ============
  let eS ← Runtime.Executor.newMetered 256 p
  let hS := Runtime.handle eS
  let cS ← Runtime.startCarriers eS p
  stage "scale arm, carriers started"
  let doneS ← Std.Mutex.new (0 : Nat)
  let allS ← LeanIn.Task.Join.new (α := Unit)
  let bodyS : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
    let k ← doneS.atomically do let k ← get; set (k + 1); return k
    if k + 1 == scaleN then
      LeanIn.Task.Join.resolve allS (Runtime.sharedPush eS) ()
    else pure ()
  for _ in List.range scaleN do
    let _ ← Runtime.Handle.spawn hS Runtime.Priority.normal bodyS
  stage "scale arm, pushed"
  let _ ← awaitRounds allS
  stage "scale arm, polled"
  cS.stop
  cS.join
  stage "scale arm, drained"
  let (remaining, _) ← eS.observe

  -- ============ clause two: one thief takes from the ring, never from the slot ============
  let e2 ← Sched.Executor.new Nat 256 (max 3 p)
  -- the ring victim: worker 0's ring holds 200 and its slot is empty, so a thief that keeps part of what it
  -- took is visible as a ring that lost more than the `stolen` it counted
  for x in List.range 200 do e2.submit x
  let ringOf (st : Sched.Snapshot Nat 256) (i : Nat) : Nat :=
    match st.workers[i]? with
    | some w => w.ring.size
    | none   => 0
  let slotOf (st : Sched.Snapshot Nat 256) (i : Nat) : Option Nat :=
    match st.workers[i]? with
    | some w => w.lifo
    | none   => none
  let thiefTid ← IO.getTID
  let victimRingBefore := ringOf (← e2.snapshot) 0
  let victimSlotBefore := slotOf (← e2.snapshot) 0
  let stolen ← e2.stealInto 1 0
  let victimRingAfter := ringOf (← e2.snapshot) 0
  let victimSlotAfter := slotOf (← e2.snapshot) 0
  -- the thief's own pool, read after the steal: the batch cut stages the second element in the thief's slot,
  -- where the design leaves it unchanged
  let thiefRingAfter := ringOf (← e2.snapshot) 1
  let thiefSlotAfter := slotOf (← e2.snapshot) 1
  let emptyVictimRingBefore := ringOf (← e2.snapshot) 1
  let stolenFromEmpty ← e2.stealInto 0 1
  -- the slot-only victim: worker 2 holds one in its slot and nothing in its ring, so the same call that
  -- reads `some` on the ring victim reads `none` here — the LIFO slot is out of a thief's reach. Its slot is
  -- read before *and* after the call and `slotStolen` is computed from the two occupancy readings, not from
  -- the call's return: under a ring-only steal an empty slot reads `none` too, so a `no` derived from the
  -- return would pass vacuously. It reads `no` exactly when the slot was occupied and is still occupied after.
  e2.spawnInto 2 900
  let slotVictimSlotBefore := slotOf (← e2.snapshot) 2
  let _ ← e2.stealInto 0 2
  let slotVictimSlotAfter := slotOf (← e2.snapshot) 2
  let slotStolen := slotVictimSlotBefore.isSome && slotVictimSlotAfter.isSome
  stage "clause two, steal read"

  -- ============ the rows: the measurement conditions, printed and never asserted ============
  let batchN := 500
  let iterations := 500
  let leaninSum ← Std.Mutex.new (0 : Nat)
  let nativeSum ← Std.Mutex.new (0 : Nat)
  let bodyJob (sink : Std.Mutex Nat) (k : Nat) : IO Unit := do
    let mut acc := k
    for i in List.range iterations do acc := (acc * 31 + i) % 1000003
    sink.atomically do set ((← get) + acc)
  -- ours: the batch on `wp` carriers, through the same capability clause one uses
  let leaninBatch (wp : Nat) : IO Nat := do
    let e ← Sched.Executor.new LeanIn.Task.Item 256 wp
    let h := Runtime.handle e
    let done ← Std.Mutex.new (0 : Nat)
    let all ← LeanIn.Task.Join.new (α := Unit)
    let fin ← LeanIn.Task.Join.new (α := Unit)
    let body : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
      bodyJob leaninSum (← done.atomically do return (← get))
      let k ← done.atomically do let k ← get; set (k + 1); return k
      if k + 1 == batchN then
        LeanIn.Task.Join.resolve all (Runtime.sharedPush e) ()
      else pure ()
    let root : LeanIn.Task.Async Unit := do
      LeanIn.Task.Async.ofIO do
        for _ in List.range batchN do
          let _ ← Runtime.Handle.spawn h Runtime.Priority.normal body
      let token ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      LeanIn.Task.Async.await ⟨all, token⟩
      let push ← LeanIn.Task.Async.push
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve fin push ())
    let t0 ← IO.monoNanosNow
    fanOutPush e wp fin root
    let t1 ← IO.monoNanosNow
    return t1 - t0
  -- the native pool: the same bodies on `Std.Async`'s own workers, whose width is this reading
  let nativeBatch : IO (Nat × Nat) := do
    let tids ← Std.Mutex.new ([] : List UInt64)
    let t0 ← IO.monoNanosNow
    Std.Async.Async.block do
      let hs ← (List.range batchN).mapM (fun k => Std.Async.async (do
        tids.atomically do set ((← get) ++ [← IO.getTID])
        bodyJob nativeSum k))
      for h in hs do let _ ← Std.Async.await h
      pure ()
    let t1 ← IO.monoNanosNow
    return (t1 - t0, (distinctOf (← tids.atomically do return (← get))).length)
  -- the batch shape, swept over `p = 1, 2, 4, 8`, ours beside the native pool's own figure in this
  -- invocation, arm-by-arm, each arm's minimum over the rounds
  let mut nativeThreads := 0
  let mut ratioP1 := 0
  let mut ratioPMax := 0
  let cores ← boxCores
  -- Our arms are capped at the box's core count, and the native pool's width is a fixed configuration taken
  -- once for the whole sweep: the two arms are therefore different widths by construction, so `ratio` reads
  -- ours-at-`p` against a fixed native pool rather than a same-width scaling, and both widths and the core
  -- count are on the rows. An arm whose `p` would exceed the core count is dropped rather than oversubscribed.
  let sweep := [1, 2, 4, 8].filter (fun wp => wp ≤ max 1 cores)
  let pMax := sweep.reverse.head?.getD 1
  for wp in sweep do
    stage s!"batch arm p = {wp}"
    let mut leaninNs := 0
    let mut nativeNs := 0
    for _ in List.range 3 do
      let l ← leaninBatch wp
      let (nv, nt) ← nativeBatch
      if leaninNs == 0 || l < leaninNs then leaninNs := l
      if nativeNs == 0 || nv < nativeNs then nativeNs := nv
      if nt > nativeThreads then nativeThreads := nt
    let ratio := if nativeNs == 0 then 0 else leaninNs * 100 / nativeNs
    if wp == 1 then ratioP1 := ratio
    if wp == pMax then ratioPMax := ratio
    IO.println s!"parbatch|p={wp}|n={batchN}|leaninUs={leaninNs / 1000}|nativeUs={nativeNs / 1000}|ratio={ratio}|nativeThreads={nativeThreads}|cores={cores}"
  -- The condition is stated to its endpoints and nowhere else: `ratio(pMax)` against `ratio(1)`, with a
  -- halving as the stated margin. The interior arms are printed and expressly not asserted between their
  -- neighbours, because four points at the recorded spread cannot resolve pointwise monotonicity.
  IO.println s!"parbatchcond|pMin=1|pMax={pMax}|ratioMin={ratioP1}|ratioMax={ratioPMax}|margin=half|met={if ratioPMax * 2 <= ratioP1 then "yes" else "no"}|nativeWidth={nativeThreads} (fixed across p)|ourArms=capped at min(8, cores={cores})|interior=reported, not asserted"
  IO.println s!"  SC18 batch checksum (printed, so neither arm's work can be elided): leanin={← leaninSum.atomically do return (← get)} native={← nativeSum.atomically do return (← get)}"

  -- the chain: a dependent chain beside a native `Task` chain, in this invocation. Each link spawns and
  -- awaits the next, so the links are sequential and — the structural half — follow the carrier that ran
  -- their parent. The staged parallel entry drives the program on the calling thread, so the chain runs on
  -- one thread and the links' own `Async.spawn`/`await` pushes (owner-made) never leave it; a link-per-leaf
  -- chain may migrate, and that is not the shape this row measures. The two arms below are the same
  -- construction with and without the arm's own per-link tid record, and only the un-instrumented arm is
  -- the recorded shape the 7.6× claim is about: a `tids.modify (· ++ …)` on each of two thousand links is
  -- quadratic and would be measured as the chain.
  let links := 2000
  let chainCarriers ← IO.mkRef 0
  let chainOurs (instrumented : Bool) : IO (Nat × Nat) := do
    let e ← Runtime.Executor.newMetered 256 p
    let tids ← IO.mkRef ([] : List UInt64)
    let fin ← LeanIn.Task.Join.new (α := Unit)
    let rec go (k : Nat) : LeanIn.Task.Async Unit := do
      if k = 0 then pure ()
      else
        let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.ofIO do
          if instrumented then tids.modify (· ++ [← IO.getTID]) else pure ())
        let _ ← LeanIn.Task.Async.await h
        go (k - 1)
    let prog : LeanIn.Task.Async Unit := do
      go links
      let push ← LeanIn.Task.Async.push
      LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve fin push ())
    -- The carriers are started, so the *construction* is an **affirmative** control rather than a
    -- construction artifact: with `p` carriers running, a thief can reach a ring item of the carrier running
    -- the chain, so a crossing is possible, and `chainCarriers` is a reading of which carrier fired each link
    -- rather than a fixed assertion. The chain's links live in the LIFO
    -- slot, which a ring-only steal cannot see. The program is
    -- pushed through the off-carrier capability and its cell is polled by a bounded round count, so the
    -- caller never drives worker 0 alongside the worker-0 carrier — the extra driver is what the staged wait
    -- accounting cannot survive at P carriers (a bounded poll cannot hang on it).
    let c ← Runtime.startCarriers e p
    let _ ← Runtime.Handle.spawn (Runtime.handle e) Runtime.Priority.normal prog
    let t0 ← IO.monoNanosNow
    let _ ← awaitRounds fin
    let t1 ← IO.monoNanosNow
    c.stop
    c.join
    return ((t1 - t0) / links, (distinctOf (← tids.get)).length)
  -- the native counterpart of the same dependent chain: one pool task spawned and joined per link, each link
  -- beginning only after the previous one completed. Spawning the next task *inside* the previous one would
  -- nest one blocked wait per link and drain the pool's threads, which is a property of the fixture rather than
  -- of the pool; the loop keeps one task in flight and is the shape the recorded native figure was taken with.
  let nativeChain : IO Nat := do
    let rec nativeGo (k : Nat) : IO Unit := do
      if k = 0 then pure ()
      else
        let t ← IO.asTask (pure ()) _root_.Task.Priority.default
        match ← IO.wait t with
        | .ok _    => pure ()
        | .error _ => pure ()
        nativeGo (k - 1)
    let t0 ← IO.monoNanosNow
    nativeGo links
    let t1 ← IO.monoNanosNow
    return (t1 - t0) / links
  let mut chainInstrNs := 0
  let mut chainPlainNs := 0
  let mut chainNativeNs := 0
  stage "chain arm start"
  for _ in List.range 3 do
    let (li, dc) ← chainOurs true
    let (lp, _) ← chainOurs false
    let nv ← nativeChain
    if chainInstrNs == 0 || li < chainInstrNs then chainInstrNs := li
    if chainPlainNs == 0 || lp < chainPlainNs then chainPlainNs := lp
    if chainNativeNs == 0 || nv < chainNativeNs then chainNativeNs := nv
    chainCarriers.set dc
  stage "chain arm done"
  -- `ratio` is a multiplier — the native per-link figure over ours — and each row names the construction it
  -- priced, because only the un-instrumented arm is comparable to the recorded chain claim.
  let mult (num den : Nat) : String :=
    if den == 0 then "-"
    else
      let h := num * 100 / den
      let frac := h % 100
      s!"{h / 100}.{if frac < 10 then "0" else ""}{frac}"
  IO.println s!"chain|construction=Async.spawn/await, per-link tid record|links={links}|leaninNs={chainInstrNs}|nativeNs={chainNativeNs}|ratio={mult chainNativeNs chainInstrNs}|chainCarriers={← chainCarriers.get}"
  IO.println s!"chain|construction=Async.spawn/await, no per-link instrumentation (recorded shape)|links={links}|leaninNs={chainPlainNs}|nativeNs={chainNativeNs}|ratio={mult chainNativeNs chainPlainNs}|chainCarriers=n/a"

  -- the driven steal against a local take: the victim's ring is refilled outside the window, then the calls
  -- are timed, so the figure is one call's cost rather than a refill's
  let sbFill := 255
  let sbRounds := 3
  stage "steal bench start"
  let eB ← Sched.Executor.new Nat 256 2
  let refill : IO Unit := do
    for x in List.range sbFill do eB.submit x
  let mut stealNs := 0
  let mut takeNs := 0
  for _ in List.range sbRounds do
    refill
    let s0 ← IO.monoNanosNow
    for _ in List.range sbFill do let _ ← eB.stealInto 1 0
    let s1 ← IO.monoNanosNow
    refill
    let t0 ← IO.monoNanosNow
    for _ in List.range sbFill do let _ ← eB.takeFor 0
    let t1 ← IO.monoNanosNow
    if stealNs == 0 || s1 - s0 < stealNs then stealNs := s1 - s0
    if takeNs == 0 || t1 - t0 < takeNs then takeNs := t1 - t0
  -- the distinct victims a round of those calls names: the driven steal names victim 0, and each local take
  -- names the victim the worker's own round-robin picks for it
  let victimsScanned := ([0, (0 + 1) % 2].eraseDups).length
  IO.println s!"stealbench|n={sbFill * sbRounds}|stealNs={stealNs / sbFill}|localTakeNs={takeNs / sbFill}|victimsScanned={victimsScanned}"

  -- ============ the records, after the rows ============
  let runNow ← IO.monoNanosNow
  let runUs := (runNow - runStart) / 1000
  -- The mode's own configuration, as an unasserted line: the wake detector compares `wokeRounds` against this
  -- bound rather than a literal, so a mode run at another bound cannot silently pass.
  IO.println s!"carrierscfg|bound={bound}|workers={p}"
  IO.println (s!"carriers|carriers={carriersStarted}|p={p}|carrierTids={tidsText carrierTids}|ranTids={tidsText ranTids}"
    ++ s!"|distinctCarriers={distinctCarriers}|carrierCount1={carrierCount1}|chainCarriers={← chainCarriers.get}"
    ++ s!"|parkedBefore={parkedBefore}|readyBefore={readyBefore}|ranTid={ranTid}|spawnTid={spawnTid}"
    ++ s!"|inWorkerTids={inWorkerTids}|wokeRounds={wokeRounds}|ran1={if ranTidList.isEmpty then "no" else "yes"}"
    ++ s!"|ran2={if ran2List.isEmpty then "no" else "yes"}|parkedAfter={parkedAfter}|readyAfter={readyAfter}"
    ++ s!"|inFlightAfter={inFlightAfter}|pendingHooks={pendingHooks}|scaleN={scaleN}|remaining={remaining}"
    ++ s!"|runUs={runUs}")
  IO.println (s!"steal|victimRingBefore={victimRingBefore}|victimSlotBefore={slotText victimSlotBefore}"
    ++ s!"|stolen={match stolen with | some _ => 1 | none => 0}|victimRingAfter={victimRingAfter}"
    ++ s!"|victimSlotAfter={slotText victimSlotAfter}"
    ++ s!"|stolenFromEmpty={match stolenFromEmpty with | some _ => 1 | none => 0}"
    ++ s!"|emptyVictimRingBefore={emptyVictimRingBefore}"
    ++ s!"|slotStolen={if slotStolen then "no" else "yes"}"
    ++ s!"|slotVictimSlotBefore={slotText slotVictimSlotBefore}"
    ++ s!"|thiefRingAfter={thiefRingAfter}|thiefSlotAfter={slotText thiefSlotAfter}"
    ++ s!"|thiefTid={thiefTid}|victimTid={thiefTid}")
  IO.println s!"sendctl|marked={marked}|unmarkedPushes=0"
  IO.println carriersCtlLine
  -- The two lines above are **descriptions, not evidence**: `sendctl|unmarkedPushes` prints the constant `0`
  -- the marked path makes true and `carriersctl|` states what the fixture is expected to exercise, both built
  -- so that they pass by construction. The authority for the near-miss rejections is the shell fixture's own
  -- exercises, not these lines, so nothing takes a printed constant here for a reading of the system.
  IO.eprintln "SC18 note: sendctl| and carriersctl| above are descriptions of the fixture's exercises, not readings of the system"
  stage "records printed"
  (← IO.getStdout).flush
  return 0

/-- Run `m` under the request scope and report how it ended. The machine's effects are its own leaves, so this
touches no socket, clock or external service. -/
def settleOutcome (m : LeanIn.Runtime.VM α) : IO (LeanIn.Runtime.Outcome α) := do
  let cell ← IO.mkRef (none : Option (LeanIn.Runtime.Outcome α))
  LeanIn.Runtime.VM.runAsync (LeanIn.Runtime.VM.requestScope m) (fun o => cell.set (some o))
  match ← cell.get with
  | some o => return o
  | none => throw (IO.userError "vm abort control: the scoped machine never resolved its raw cell")

/-- An outcome's tag and reason, for a control's assertion to name what it saw. -/
def outcomeText {α : Type} : LeanIn.Runtime.Outcome α → String
  | .ok _ => "ok"
  | .error e => "error " ++ toString e
  | .aborted r => "aborted " ++ toString r

/-- **The VM abort controls.** An abort is not a raise: it passes `tryE` and `attempt` wherever it happens, only
`tryAbort` handles it, and the transport wrapper classifies only the operation it wraps — a client's later
`throwE` stays ordinary. These fail this executable if any clause does not hold. -/
def controlVMAbort : IO Unit := do
  let sentinel := IO.userError "vm abort control: transport sentinel"
  let abortedWant := "aborted " ++ toString sentinel
  let errorWant := "error " ++ toString sentinel
  let expect {α : Type} (label : String) (want : String) (m : LeanIn.Runtime.VM α) : IO Unit := do
    let got := outcomeText (← settleOutcome m)
    unless got == want do
      throw (IO.userError s!"vm abort control: {label}: expected {want}, got {got}")
  -- Where the abort is raised, and what catches it.
  expect "a direct abort under the request scope" abortedWant (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit)
  expect "an abort behind VM.attempt" abortedWant
    (LeanIn.Runtime.VM.attempt (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit))
  expect "an abort behind tryE" abortedWant
    (.tryE (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit) fun _ => return ())
  -- The transport wrapper: its own failure aborts, and the classification stops at the operation.
  expect "a transport failure under the request scope" abortedWant
    (LeanIn.Runtime.VM.abortOnFailure (fun (_ : Unit → IO Unit) (fail : IO.Error → IO Unit) => fail sentinel))
  expect "a transport failure behind VM.attempt" abortedWant
    (LeanIn.Runtime.VM.attempt (LeanIn.Runtime.VM.abortOnFailure (fun (_ : Unit → IO Unit) (fail : IO.Error → IO Unit) => fail sentinel)))
  expect "an ordinary throw after a successful wrapped leaf" errorWant
    (do discard (LeanIn.Runtime.VM.abortOnFailure fun kok _ => kok ())
        throw sentinel : LeanIn.Runtime.VM Unit)
  expect "an abort after a successful wrapped leaf" abortedWant
    (do discard (LeanIn.Runtime.VM.abortOnFailure fun kok _ => kok ())
        LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit)
  -- The lifted leaf: its own failure is ordinary, and it carries the abort channel for what follows.
  expect "a lifted IO failure" errorWant
    (monadLift (throw sentinel : IO Unit) : LeanIn.Runtime.VM Unit)
  -- An unscoped abort has no value to resolve, so the runner fails loudly rather than closing quietly.
  let uncaught (label : String) (act : IO Unit) : IO Unit := do
    let caught ← IO.mkRef (none : Option String)
    try act catch e => caught.set (some (toString e))
    match ← caught.get with
    | none => throw (IO.userError s!"vm abort control: {label}: the abort was swallowed")
    | some m =>
      unless m == toString sentinel do
        throw (IO.userError s!"vm abort control: {label}: raised {m}, expected {toString sentinel}")
  uncaught "VM.run" (LeanIn.Runtime.VM.run (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit))
  let cell : LeanIn.Runtime.RawCell Unit ← LeanIn.Runtime.RawCell.new
  uncaught "VM.runToCell" (LeanIn.Runtime.VM.runToCell (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit) cell)
  -- A scoped machine completes both runners: the scope consumes the abort, so nothing reaches the top-level throw
  -- and the raw cell is resolved with the tagged outcome.
  let runFailure ← IO.mkRef (none : Option String)
  try
    LeanIn.Runtime.VM.run (do
      discard (LeanIn.Runtime.VM.requestScope (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit))
      pure ())
  catch e => runFailure.set (some (toString e))
  match ← runFailure.get with
  | none => pure ()
  | some m => throw (IO.userError s!"vm abort control: a scoped VM.run raised {m}")
  let cellOutcome ← IO.mkRef (none : Option String)
  let scopedCell : LeanIn.Runtime.RawCell (LeanIn.Runtime.Outcome Unit) ← LeanIn.Runtime.RawCell.new
  LeanIn.Runtime.VM.runToCell
    (LeanIn.Runtime.VM.requestScope (LeanIn.Runtime.VM.abort sentinel : LeanIn.Runtime.VM Unit)) scopedCell
  LeanIn.Runtime.RawCell.await scopedCell (fun o => cellOutcome.set (some (outcomeText o)))
  match ← cellOutcome.get with
  | none => throw (IO.userError "vm abort control: a scoped VM.runToCell left its cell unresolved")
  | some got =>
    unless got == abortedWant do
      throw (IO.userError s!"vm abort control: a scoped VM.runToCell resolved {got}, expected {abortedWant}")
  IO.println ("vmabort|abort-bypasses-attempt=yes|abort-bypasses-tryE=yes|transport-aborts=yes"
    ++ "|later-throw-ordinary=yes|unscoped-abort-loud=yes|scoped-runners-complete=yes")

/-- **The transport slot's runtime contract.**

Every scenario runs on one carrier with a harness clock: no socket, no live clock, no real sleep. A waiting
`recv?` is woken by a publication; a stop winner and a deadline winner each leave a published outcome for the
next read; repeated cancelled waits keep the readiness list bounded; and `close` lets a buffered outcome be
taken before it reports `.closed`. The readiness count is the slot's diagnostic, not carrier surface, and the
scenario asserts it stays small rather than trusting the sweep's shape.

Diagnostic: `lake exe controls --transport-slot-contract`. -/
private def runSlot {α : Type}
    (prog : Runtime.Hooks → Runtime.Clock → LeanIn.Task.Async α) : IO α := do
  let hooks ← Runtime.Hooks.new
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  Runtime.runVirtual hc e (prog hooks clock)

def transportSlotContract : IO UInt32 := do
  let neverStop : IO (LeanIn.Task.Task Unit) := do
    let cell ← LeanIn.Task.Join.new
    let token ← LeanIn.Task.Cancel.new
    return ⟨cell, token⟩
  let publishWakes ← runSlot fun hooks clock => do
    let slot ← monadLift (LeanIn.Net.ReadSlot.new : IO LeanIn.Net.ReadSlot)
    let stop ← monadLift neverStop
    let h ← LeanIn.Task.Async.spawn
      ((LeanIn.Net.ReadSlot.recv? slot hooks clock stop none))
    Runtime.Time.sleep clock 1
    let _ ← (LeanIn.Net.ReadSlot.publish slot (.ok (some "abc".toUTF8)))
    let r ← LeanIn.Task.Async.await h
    return match r with
      | .ok (some (some bytes)) => bytes == "abc".toUTF8
      | _ => false
  let (stopStopped, stopKept) ← runSlot fun hooks clock => do
    let slot ← monadLift (LeanIn.Net.ReadSlot.new : IO LeanIn.Net.ReadSlot)
    let cell ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let token ← monadLift (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
    let stop : LeanIn.Task.Task Unit := ⟨cell, token⟩
    let h ← LeanIn.Task.Async.spawn
      ((LeanIn.Net.ReadSlot.recv? slot hooks clock stop none))
    Runtime.Time.sleep clock 1
    let push ← LeanIn.Task.Async.push
    monadLift (LeanIn.Task.Join.resolveFirst cell push ())
    let r1 ← LeanIn.Task.Async.await h
    let stopped := match r1 with | .ok none => true | _ => false
    let _ ← (LeanIn.Net.ReadSlot.publish slot (.ok (some "def".toUTF8)))
    let stop2 ← monadLift neverStop
    let r2 ← (LeanIn.Net.ReadSlot.recv? slot hooks clock stop2 none)
    let kept := match r2 with
      | .ok (some (some bytes)) => bytes == "def".toUTF8
      | _ => false
    return (stopped, kept)
  let (deadlineExpired, deadlineKept) ← runSlot fun hooks clock => do
    let slot ← monadLift (LeanIn.Net.ReadSlot.new : IO LeanIn.Net.ReadSlot)
    let stop ← monadLift neverStop
    let r1 ← (LeanIn.Net.ReadSlot.recv? slot hooks clock stop (some 10))
    let expired := match r1 with | .error .deadline => true | _ => false
    let _ ← (LeanIn.Net.ReadSlot.publish slot (.ok (some "ghi".toUTF8)))
    let r2 ← (LeanIn.Net.ReadSlot.recv? slot hooks clock stop none)
    let kept := match r2 with
      | .ok (some (some bytes)) => bytes == "ghi".toUTF8
      | _ => false
    return (expired, kept)
  let (bounded, readyCount) ← runSlot fun hooks clock => do
    let slot ← monadLift (LeanIn.Net.ReadSlot.new : IO LeanIn.Net.ReadSlot)
    let _ ← (List.range 64).forM fun _ => do
      let cell ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      let token ← monadLift (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
      let stop : LeanIn.Task.Task Unit := ⟨cell, token⟩
      let push ← LeanIn.Task.Async.push
      monadLift (LeanIn.Task.Join.resolveFirst cell push ())
      let _ ← (LeanIn.Net.ReadSlot.recv? slot hooks clock stop none)
      pure ()
    let count ← monadLift (LeanIn.Net.ReadSlot.readyCount slot)
    return (decide (count <= 2), count)
  let (closeDrains, closedSecond) ← runSlot fun hooks clock => do
    let slot ← monadLift (LeanIn.Net.ReadSlot.new : IO LeanIn.Net.ReadSlot)
    let _ ← (LeanIn.Net.ReadSlot.publish slot (.ok (some "jkl".toUTF8)))
    monadLift (LeanIn.Net.ReadSlot.close slot)
    let stop ← monadLift neverStop
    let r1 ← (LeanIn.Net.ReadSlot.recv? slot hooks clock stop none)
    let r2 ← (LeanIn.Net.ReadSlot.recv? slot hooks clock stop none)
    let drained := match r1 with
      | .ok (some (some bytes)) => bytes == "jkl".toUTF8
      | _ => false
    let closed := match r2 with | .error .closed => true | _ => false
    return (drained, closed)
  IO.println s!"transportSlot|publishWakes={publishWakes}|stopStopped={stopStopped}|stopKept={stopKept}|deadlineExpired={deadlineExpired}|deadlineKept={deadlineKept}|bounded={bounded}|readyCount={readyCount}|closeDrains={closeDrains}|closedSecond={closedSecond}"
  return 0

/-- A stop handle that is never resolved: the affirmative shape for a read that must wait or expire. -/
private def neverStopTask : IO (LeanIn.Task.Task Unit) := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  return ⟨cell, token⟩

/-- One carrier error in the shape a control record prints. -/
private def sizeNetWord : LeanIn.Net.Error → String
  | .connect m => s!"connect|{m}"
  | .dns m => s!"dns|{m}"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => s!"io|{m}"

/-- **One sized-read round over a real loopback socket.** The peer is gated until the seed read has stopped, so
the reader's 65,536-byte native read is still in flight when the seed returns and the next chips arrive. The
round then reads with `size` until end of stream and reports each returned chunk length, the concatenation, and
whether EOF was observed. No polling and no new diagnostic hook: the seed's own stop and `waitReaderStart` are the
barrier. -/
private def tcpSizedRound (size : UInt64) (payload : ByteArray) :
    IO (Except String (List Nat × ByteArray × Bool)) := do
  let hooks ← Runtime.Hooks.new
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let addr ← Runtime.Listener.sockName l
  let release ← IO.Promise.new (α := Except IO.Error Unit)
  let released ← IO.mkRef false
  let fireRelease : IO Unit := do
    unless (← released.get) do
      released.set true
      release.resolve (Except.ok ())
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync LeanIn.Net.Error
      (Except LeanIn.Net.Error (List Nat × ByteArray × Bool)) := do
    let c ← LeanIn.Net.Tcp.connectAddr addr 5000
    let server ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.spawn
        (Runtime.serveNJoin hooks l 1 (fun c => do
          let _ ← Runtime.Leaf.awaitPromiseE hooks release
          let _ ← LeanIn.Runtime.Io.sendAll c #[payload]
          pure ())))
    let hooks2 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.ofIO Runtime.Hooks.new)
    let clock := Runtime.Clock.live hooks2
    let stopCell ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit)))
    let stopToken ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new)
    let stopPush ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let stop : LeanIn.Task.Task Unit := ⟨stopCell, stopToken⟩
    let stopRead : IO Unit := LeanIn.Task.Join.resolveFirst stopCell stopPush ()
    let clientOutcome : Except LeanIn.Net.Error (List Nat × ByteArray × Bool) ← try
      let seed ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn
        (LeanIn.Net.Tcp.recv? c hooks2 clock stop none))
      let _ ← LeanIn.Net.Tcp.waitReaderStart c
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO stopRead)
      match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await seed) with
      | .ok none => pure ()
      | _ => throw (.io "the seed read did not stop before the payload was sent")
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO fireRelease)
      let stop2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO neverStopTask)
      let mut acc : ByteArray := ByteArray.empty
      let mut sizes : List Nat := []
      let mut eof := false
      let mut fuel : Nat := 8
      while !eof && fuel > 0 do
        fuel := fuel - 1
        match ← LeanIn.Net.Tcp.recvSized? c size hooks2 clock stop2 (some 2000) with
        | none => eof := true
        | some none => eof := true
        | some (some bytes) =>
            sizes := sizes ++ [bytes.size]
            acc := acc ++ bytes
      pure (.ok (sizes, acc, eof))
    catch err =>
      LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO stopRead)
      pure (.error err)
    LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO fireRelease)
    let serverOutcome ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await server)
    match serverOutcome with
    | .ok () => pure clientOutcome
    | .error err => pure (.error (.io s!"TCP read-size server failed: {err}"))
  let outcome : Except LeanIn.Net.Error
      (Except LeanIn.Net.Error (List Nat × ByteArray × Bool)) ← Runtime.run e prog
  match outcome with
  | .ok (.ok r) => return .ok r
  | .ok (.error err) => return .error (sizeNetWord err)
  | .error err => return .error (sizeNetWord err)

/-- **Bound, normalization and suffix conservation for the sized read.** Actor: the `controls` executable
driving a fresh TCP client against a gated loopback peer. Boundary: `lake exe controls --transport-read-size`.
Given a reader with a 65,536-byte read in flight and a stopped seed read, and five bytes arriving, when sized
reads at 1, 2, 0 and above the cap consume them, then the size-1 round returns five one-byte chunks, the size-2
round returns 2+2+1, each exactly once and in order, the zero and above-cap rounds return the whole payload, and
the normalizer maps zero and above-cap to 65,536. -/
def transportReadSizeContract : IO UInt32 := do
  let normalizeOk :=
    LeanIn.Net.normalizeReadSize 0 == 65536 &&
    LeanIn.Net.normalizeReadSize 1 == 1 &&
    LeanIn.Net.normalizeReadSize 2 == 2 &&
    LeanIn.Net.normalizeReadSize 65536 == 65536 &&
    LeanIn.Net.normalizeReadSize 65537 == 65536
  let payload : ByteArray := "hello".toUTF8
  let one ← tcpSizedRound 1 payload
  let small ← tcpSizedRound 2 payload
  let zero ← tcpSizedRound 0 payload
  let above ← tcpSizedRound 65537 payload
  let roundOk (expect : List Nat) (r : Except String (List Nat × ByteArray × Bool)) : Bool :=
    match r with
    | .ok (sizes, bytes, eof) => sizes == expect && bytes == payload && eof
    | .error _ => false
  let oneOk := roundOk [1, 1, 1, 1, 1] one
  let smallOk := roundOk [2, 2, 1] small
  let zeroOk := roundOk [5] zero
  let aboveOk := roundOk [5] above
  let oneDetail := match one with
    | .ok (sizes, bytes, eof) => s!"oneSizes={sizes}|oneBytes={String.fromUTF8! bytes}|oneEof={eof}"
    | .error m => s!"oneError={m}"
  let detail := match small with
    | .ok (sizes, bytes, eof) => s!"smallSizes={sizes}|smallBytes={String.fromUTF8! bytes}|smallEof={eof}"
    | .error m => s!"smallError={m}"
  let zeroDetail := match zero with
    | .ok (sizes, bytes, _) => s!"zeroSizes={sizes}|zeroBytes={String.fromUTF8! bytes}"
    | .error m => s!"zeroError={m}"
  let aboveDetail := match above with
    | .ok (sizes, bytes, _) => s!"aboveSizes={sizes}|aboveBytes={String.fromUTF8! bytes}"
    | .error m => s!"aboveError={m}"
  IO.println s!"transportReadSize|normalize={normalizeOk}|one={oneOk}|small={smallOk}|zero={zeroOk}|above={aboveOk}|{oneDetail}|{detail}|{zeroDetail}|{aboveDetail}"
  return if normalizeOk && oneOk && smallOk && zeroOk && aboveOk then 0 else 1

/-- **R1 — a closed channel drains before it reports closed.** Actor: the `controls` executable driving a
`LeanIn.Task.Sync.Channel`. Boundary: `lake exe controls --service-runtime-contract R1`; the shell fixture reads
the one `serviceChannel|` record. Given a channel of capacity 2 and four spawned senders, and a second channel
with one spawned sender of three values. When the senders have all entered `send`, the channel is closed twice,
the receiver drains, and a further send is attempted. Then every accepted value is still readable before
`RecvResult.closed`; the senders parked at close all report `SendResult.closed` and none stays parked; a later
send is refused rather than enqueued; the close is idempotent; and the single sender's values arrive in FIFO
order. No socket, no live clock, no real sleep: barriers are promises and the harness clock. -/
def serviceChannelContract : IO UInt32 := do
  let prog : Runtime.Hooks → Runtime.Clock → LeanIn.Task.Async _ := fun hooks clock => do
    let cap := 2
    let n := 4
    let c ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.new Nat cap)
    let resultsRef ← IO.mkRef ([] : List (Nat × String))
    let started ← (List.range n).mapM fun _ =>
      LeanIn.Task.Async.ofIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    -- the multi-sender phase: every sender enters `send` before the close, so two are accepted and two park
    let senders ← (started.zip (List.range n)).mapM fun (p, i) => LeanIn.Task.Async.spawn (do
      LeanIn.Task.Async.ofIO (p.resolve (Except.ok ()))
      let r ← LeanIn.Task.Sync.Channel.send c (10 + i)
      let text := match r with | .sent => "sent" | .full => "full" | .closed => "closed"
      LeanIn.Task.Async.ofIO (resultsRef.modify (fun xs => (i, text) :: xs)))
    for p in started do
      let _ ← Runtime.Leaf.awaitPromiseE hooks p
    let mut parkedBefore : Nat := 0
    for h in senders do
      if (← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? h.cell)).isNone then parkedBefore := parkedBefore + 1
    -- a further `send` is refused; the affirmative control is before the close, on a fresh channel
    let ctl ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.new Nat 1)
    let push ← LeanIn.Task.Async.push
    let ctl1 ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.trySend ctl 7 push)
    let ctl2 ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.tryRecv ctl push)
    let ctlOpen := match (ctl1, ctl2) with
      | (.sent, .value v) => v == 7
      | _ => false
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close ctl)
    let ctl3 ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.tryRecv ctl push)
    let ctlClosed := ctl3 == .closed
    let ctl4 ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.trySend ctl 8 push)
    let ctlSendAfter := ctl4 == .closed
    -- close, let the woken senders run, then inspect whether any is still parked
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close c)
    Runtime.Time.sleep clock 1
    let mut senderParked : Bool := false
    for h in senders do
      if (← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? h.cell)).isNone then senderParked := true
    let results ← LeanIn.Task.Async.ofIO (resultsRef.get)
    let acceptedValues := (results.filter (fun (_, s) => s == "sent")).map (fun (i, _) => 10 + i)
    let closedCount := (results.filter (fun (_, s) => s == "closed")).length
    let drainedList ← LeanIn.Task.Sync.Channel.drain c
    let sortedEq (xs ys : List Nat) : Bool := xs.mergeSort (· ≤ ·) == ys.mergeSort (· ≤ ·)
    let valuesMatch := sortedEq drainedList acceptedValues
    let afterDrain ← LeanIn.Task.Sync.Channel.recv c
    let drainClosed := afterDrain == .closed
    let sendAfterClose := (← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.trySend c 99 push)) == .closed
    let nothingEnqueuedAfterClose := (← LeanIn.Task.Sync.Channel.tryRecv c push) == .closed
    -- the second close, observed after the queue is drained: the channel stays closed and usable
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close c)
    let secondClose := (← LeanIn.Task.Sync.Channel.tryRecv c push) == .closed
    -- the FIFO clause: one sender of three values against capacity two, so its third send parks
    let fc ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.new Nat 2)
    let fStarted ← LeanIn.Task.Async.ofIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let fh ← LeanIn.Task.Async.spawn (do
      LeanIn.Task.Async.ofIO (fStarted.resolve (Except.ok ()))
      let _ ← LeanIn.Task.Sync.Channel.send fc 1
      let _ ← LeanIn.Task.Sync.Channel.send fc 2
      let _ ← LeanIn.Task.Sync.Channel.send fc 3
      pure ())
    let _ ← Runtime.Leaf.awaitPromiseE hooks fStarted
    let f1 ← LeanIn.Task.Sync.Channel.recv fc
    let f2 ← LeanIn.Task.Sync.Channel.recv fc
    let f3 ← LeanIn.Task.Sync.Channel.recv fc
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close fc)
    let f4 ← LeanIn.Task.Sync.Channel.recv fc
    let _ ← LeanIn.Task.Async.await fh
    let fifo := [f1, f2, f3].filterMap fun r => match r with | .value v => some v | _ => none
    let fifoClosed := f4 == .closed
    return (acceptedValues.mergeSort (· ≤ ·), parkedBefore, !senderParked, closedCount, (drainedList.mergeSort (· ≤ ·)),
            valuesMatch, drainClosed, secondClose, sendAfterClose, nothingEnqueuedAfterClose, ctlOpen, ctlClosed,
            ctlSendAfter, fifo, fifoClosed)
  let (acceptedValues, parkedBeforeClose, noSenderParked, closedSenders, drained, valuesMatch, drainClosed,
       secondClose, sendAfterClose, nothingEnqueuedAfterClose, ctlOpen, ctlClosed, ctlSendAfter, fifo, fifoClosed) ←
    runSlot prog
  let br (xs : List Nat) : String := "[" ++ String.intercalate "," (xs.map toString) ++ "]"
  IO.println s!"serviceChannel|acceptedCount={acceptedValues.length}|acceptedValues={br acceptedValues}|parkedBeforeClose={parkedBeforeClose}|noSenderParked={noSenderParked}|closedSenders={closedSenders}|drained={br drained}|valuesMatch={valuesMatch}|drainClosed={drainClosed}|secondClose={secondClose}|sendAfterClose={if sendAfterClose then "closed" else "other"}|nothingEnqueuedAfterClose={nothingEnqueuedAfterClose}|ctlOpen={if ctlOpen then "value" else "other"}|ctlClosed={if ctlClosed then "closed" else "other"}|ctlSendAfter={if ctlSendAfter then "closed" else "other"}|fifo={br fifo}|fifoClosed={fifoClosed}"
  return 0

/-- **R2 — a spawned consumer's cancel cancels only its wait; closing the carrier retires the reader.** Actor:
the `controls` executable, with a reader task that owns the read and a spawned consumer awaiting the slot.
Boundary: `lake exe controls --service-runtime-contract R2`; the fixture reads the one `serviceReader|` record.
Given a `LeanIn.Net.ReadSlot` whose reader is parked on its own read and publishes when the read completes, a
consumer spawned on `ReadSlot.recv?` with a stop handle. When the stop is resolved, the consumer returns; the
read later completes and the next consumer takes the bytes; a deadline then expires on another consumer; and
the slot is closed before the reader's next publication. Then the stopped read returns `.ok none` without a
clock advance and with the reader still parked (the stop cancelled the wait, not the reader or a take); the
bytes the reader publishes afterwards are still there for the next read; the deadline expires at its stated
instant and likewise consumes nothing; and the close makes the reader's next publication `.error .closed`, so
the reader returns. No socket, no live clock: a harness clock and promises. -/
def serviceReaderContract : IO UInt32 := do
  let prog : Runtime.Hooks → Runtime.Clock → LeanIn.Task.Async _ := fun hooks clock => do
    let slot ← LeanIn.Task.Async.ofIO (LeanIn.Net.ReadSlot.new : IO LeanIn.Net.ReadSlot)
    let gate1 ← LeanIn.Task.Async.ofIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let gate2 ← LeanIn.Task.Async.ofIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let gate3 ← LeanIn.Task.Async.ofIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let readerReady ← LeanIn.Task.Async.ofIO (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let retiredRef ← IO.mkRef false
    -- The reader owns each read: it awaits the read's completion, then publishes; a closed slot refuses the
    -- publication and the reader retires. Nothing here cancels the read.
    let reader : LeanIn.Task.Async Unit := do
      LeanIn.Task.Async.ofIO (readerReady.resolve (Except.ok ()))
      let _ ← Runtime.Leaf.awaitPromiseE hooks gate1
      let r1 ← LeanIn.Net.ReadSlot.publish slot (.ok (some "first".toUTF8))
      match r1 with
      | .error .closed => LeanIn.Task.Async.ofIO (retiredRef.set true); return ()
      | _ =>
        let _ ← Runtime.Leaf.awaitPromiseE hooks gate2
        let r2 ← LeanIn.Net.ReadSlot.publish slot (.ok (some "second".toUTF8))
        match r2 with
        | .error .closed => LeanIn.Task.Async.ofIO (retiredRef.set true); return ()
        | _ =>
          let _ ← Runtime.Leaf.awaitPromiseE hooks gate3
          let r3 ← LeanIn.Net.ReadSlot.publish slot (.ok (some "third".toUTF8))
          match r3 with
          | .error .closed => LeanIn.Task.Async.ofIO (retiredRef.set true)
          | _ => pure ()
    let readerH ← LeanIn.Task.Async.spawn reader
    let _ ← Runtime.Leaf.awaitPromiseE hooks readerReady
    -- the stopped consumer: it parks on the slot, the stop wins, and the reader must still be parked
    let stopCell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let stopToken ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
    let stop : LeanIn.Task.Task Unit := ⟨stopCell, stopToken⟩
    let consumer ← LeanIn.Task.Async.spawn (LeanIn.Net.ReadSlot.recv? slot hooks clock stop none)
    Runtime.Time.sleep clock 1
    let before ← LeanIn.Task.Async.ofIO clock.now
    let push ← LeanIn.Task.Async.push
    LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst stopCell push ())
    let r1 ← LeanIn.Task.Async.await consumer
    let after ← LeanIn.Task.Async.ofIO clock.now
    let stopStopped := match r1 with | .ok none => true | _ => false
    let stopBound := after == before
    let readerAliveAfterStop := (← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? readerH.cell)).isNone
    -- the cancelled wait consumed nothing: the read completes and the next consumer takes the bytes
    LeanIn.Task.Async.ofIO (gate1.resolve (Except.ok ()))
    let next ← LeanIn.Task.Async.ofIO neverStopTask
    let r2 ← LeanIn.Net.ReadSlot.recv? slot hooks clock next none
    let stopKept := match r2 with | .ok (some (some b)) => b == "first".toUTF8 | _ => false
    -- a deadline cancels only its wait too, and expires at its own stated instant
    let beforeD ← LeanIn.Task.Async.ofIO clock.now
    let r3 ← LeanIn.Net.ReadSlot.recv? slot hooks clock next (some 10)
    let afterD ← LeanIn.Task.Async.ofIO clock.now
    let deadlineExpired := match r3 with | .error .deadline => true | _ => false
    -- The deadline is armed with the 10 ms API offset; the clock's reading is nanoseconds.
    let deadlineBound := afterD == beforeD + 10_000_000
    LeanIn.Task.Async.ofIO (gate2.resolve (Except.ok ()))
    let r4 ← LeanIn.Net.ReadSlot.recv? slot hooks clock next none
    let deadlineKept := match r4 with | .ok (some (some b)) => b == "second".toUTF8 | _ => false
    let readerAliveBeforeClose := (← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? readerH.cell)).isNone
    -- closing the carrier retires the reader at its next publication, not by cancelling the read
    LeanIn.Task.Async.ofIO (LeanIn.Net.ReadSlot.close slot)
    LeanIn.Task.Async.ofIO (gate3.resolve (Except.ok ()))
    let _ ← LeanIn.Task.Async.await readerH
    let readerCompleted := (← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.value? readerH.cell)).isSome
    let readerRetired ← LeanIn.Task.Async.ofIO retiredRef.get
    return (stopStopped, stopBound, stopKept, readerAliveAfterStop, deadlineExpired, deadlineBound,
            deadlineKept, readerAliveBeforeClose, readerCompleted, readerRetired)
  let (stopStopped, stopBound, stopKept, readerAliveAfterStop, deadlineExpired, deadlineBound,
       deadlineKept, readerAliveBeforeClose, readerCompleted, readerRetired) ← runSlot prog
  IO.println s!"serviceReader|stopStopped={stopStopped}|stopBound={stopBound}|stopKept={stopKept}|readerAliveAfterStop={readerAliveAfterStop}|deadlineExpired={deadlineExpired}|deadlineBound={deadlineBound}|deadlineKept={deadlineKept}|readerAliveBeforeClose={readerAliveBeforeClose}|readerCompleted={readerCompleted}|readerRetired={readerRetired}"
  return 0

/-- **R3 — outstanding handlers are counted and waited for, and a failed one is still counted out.** Actor: the
`controls` executable running a service-shaped shell on `LeanIn.Task.Sync.WaitGroup` and `Channel`. Boundary:
`lake exe controls --service-runtime-contract R3`; the fixture reads the one `serviceWait|` record. Given a
wait group, one channel, and four spawned handlers (three publish and finish, one fails before publishing),
with the group's waiter spawned first. When the handlers are all outstanding the group's `wait` is observed,
the handlers' gate is opened, `wait` returns, and the channel is closed and drained. Then `wait` did not return
while work was outstanding (`waitBlockedWhileOutstanding`) and did return after every handler finished,
including the failed one (`failureCounted`); the count at return is zero; the drain returns exactly the three
published values after the close; `wait` on a zero group returns without parking; and `done` with nothing
outstanding is refused while a matched `done` is accepted. -/
def serviceWaitContract : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let n := 4
  let enteredRef ← IO.mkRef (0 : Nat)
  let allEntered ← IO.Promise.new (α := Except IO.Error Unit)
  let gate ← IO.Promise.new (α := Except IO.Error Unit)
  let finishedRef ← IO.mkRef ([] : List Nat)
  let failedRef ← IO.mkRef (0 : Nat)
  let waitReturnedRef ← IO.mkRef false
  let pendingAtReturnRef ← IO.mkRef (99 : Nat)
  let zeroWaitRef ← IO.mkRef false
  let program : LeanIn.Task.Async
      (Bool × Bool × Bool × Nat × Nat × Nat × Nat × List Nat × Bool × String × String) := do
    let wg ← LeanIn.Task.Async.ofIO LeanIn.Task.Sync.WaitGroup.new
    -- a `wait` on a group with nothing outstanding returns without parking
    LeanIn.Task.Sync.WaitGroup.wait wg
    LeanIn.Task.Async.ofIO (zeroWaitRef.set true)
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.WaitGroup.add wg n)
    let ch ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.new Nat n)
    -- the waiter is spawned first, so it parks while the count is non-zero
    let watcher ← LeanIn.Task.Async.spawn (do
      LeanIn.Task.Sync.WaitGroup.wait wg
      let p ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.WaitGroup.pending wg)
      LeanIn.Task.Async.ofIO (pendingAtReturnRef.set p)
      LeanIn.Task.Async.ofIO (waitReturnedRef.set true))
    let handlers ← (List.range n).mapM fun i => LeanIn.Task.Async.spawn (do
      let c ← LeanIn.Task.Async.ofIO (enteredRef.modifyGet fun c => (c + 1, c + 1))
      if c == n then LeanIn.Task.Async.ofIO (allEntered.resolve (Except.ok ()))
      let _ ← Runtime.Leaf.awaitPromiseE hooks gate
      -- the handler is a failing computation; its failure is caught at its own boundary, which still does
      let body : LeanIn.Task.EAsync IO.Error Unit := do
        if i == n - 1 then
          throw (IO.userError "service-runtime-contract: handler failed")
        else
          let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Sync.Channel.send ch (100 + i))
          LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (finishedRef.modify (fun xs => i :: xs)))
      let r ← body
      match r with
      | .ok _ => pure ()
      | .error _ => LeanIn.Task.Async.ofIO (failedRef.modify (· + 1))
      LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.WaitGroup.done wg))
    let _ ← Runtime.Leaf.awaitPromiseE hooks allEntered
    let blocked ← LeanIn.Task.Async.ofIO waitReturnedRef.get
    LeanIn.Task.Async.ofIO (gate.resolve (Except.ok ()))
    let _ ← LeanIn.Task.Async.await watcher
    for h in handlers do
      let _ ← LeanIn.Task.Async.await h
    let pendingAfter ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.WaitGroup.pending wg)
    let finished ← LeanIn.Task.Async.ofIO finishedRef.get
    let failed ← LeanIn.Task.Async.ofIO failedRef.get
    let waitReturned ← LeanIn.Task.Async.ofIO waitReturnedRef.get
    let pendingAtReturn ← LeanIn.Task.Async.ofIO pendingAtReturnRef.get
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.close ch)
    let drained ← LeanIn.Task.Sync.Channel.drain ch
    let sortedEq (xs ys : List Nat) : Bool := xs.mergeSort (· ≤ ·) == ys.mergeSort (· ≤ ·)
    let drainedOk := sortedEq drained (finished.map (fun i => 100 + i))
    -- a `done` with nothing outstanding is refused; a matched `done` is accepted (the affirmative control)
    let fresh ← LeanIn.Task.Async.ofIO LeanIn.Task.Sync.WaitGroup.new
    let overdone ← LeanIn.Task.Async.ofIO (show IO String from do
      try
        LeanIn.Task.Sync.WaitGroup.done fresh
        pure "accepted"
      catch _ => pure "refused")
    let g2 ← LeanIn.Task.Async.ofIO LeanIn.Task.Sync.WaitGroup.new
    LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.WaitGroup.add g2 1)
    let normalDone ← LeanIn.Task.Async.ofIO (show IO String from do
      try
        LeanIn.Task.Sync.WaitGroup.done g2
        pure "accepted"
      catch _ => pure "refused")
    return (← LeanIn.Task.Async.ofIO zeroWaitRef.get, !blocked, waitReturned, finished.length, failed, pendingAfter,
            pendingAtReturn, drained, drainedOk, overdone, normalDone)
  let (zeroWait, blocked, returned, finishedN, failedN, pendingAfter, pendingAtReturn, drained, drainedOk,
       overdone, normalDone) ← Runtime.run e program
  let br (xs : List Nat) : String := "[" ++ String.intercalate "," ((xs.mergeSort (· ≤ ·)).map toString) ++ "]"
  IO.println s!"serviceWait|zeroWait={zeroWait}|waitBlockedWhileOutstanding={blocked}|waitReturned={returned}|allFinished={finishedN}|failureCounted={failedN}|pendingAfter={pendingAfter}|pendingAtReturn={pendingAtReturn}|drained={br drained}|drainedMatch={drainedOk}|overdone={overdone}|normalDone={normalDone}"
  return 0

/-! **S1 service affinity.** One compiled handler body runs three times on one executor with two carriers:
through the affine service's per-entry capability, through the ordinary shared-resume service with no local hop,
and through the affine service with the body resuming through the shared inject instead of the capability it was
handed. The caller holds the carrier the handler's first step fired on, resolves the awaited handle from another
carrier, and reads which carrier ran the post-await continuation. The control prints one record per arm and
leaves the verdict to the scenario's fixture.

The crossing is deterministic and event-driven throughout, with no clock read and no elapsed-time assertion:
each carrier reports its own startup through a no-op item on its own pinned lane, the held carrier takes a gate
item on that lane (a lane only its owner drains), the free carrier takes the waiter from the shared inject, and a
fence queued behind the waiter on the same route reports when the waiter has been processed. For an arm whose
continuation is delivered through the shared route, the driver also waits for the continuation's own entry
acknowledgement before it releases the held carrier: the fence proves the waiter was processed, but the
continuation's delivery is a later item, and releasing first would let either carrier take it. The affine arm's
continuation is queued on the held carrier's own lane, so that arm releases first and then waits for the
continuation — waiting for it under the hold would be the deadlock. The held gate item signals its own completion
on the held lane once its release returns, and the driver waits for that acknowledgement before it waits on the
continuation, so no next submission begins while the held item is still in flight. The assertion is the relation
between the carrier that ran the first step and the carrier that ran the continuation; token presence is never
read. -/

namespace ServiceAffinity

/-- A one-shot event: a flag under a lock and a condition variable to park on, signalled under the same lock
the waiter re-checks it under. -/
structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- The thread this step is running on, read where it runs. -/
private def threadNat : IO Nat := do return (← IO.getTID).toNat

/-- One arm's observation points: the carrier of the first step, the carrier of the post-await continuation,
and the published answers and faults. -/
structure Arm where
  before      : IO.Ref (Option Nat)
  after       : IO.Ref (Option Nat)
  published   : IO.Ref (List Nat)
  faults      : IO.Ref Nat
  beforeReady : Event
  afterDone   : Event
  /-- Signalled by the post-await continuation itself, as soon as it has recorded its carrier: the driver's
  acknowledgement that the continuation's item ran. A fence behind the waiter reports only that the waiter was
  processed; a shared-route arm's continuation is a later item again. -/
  afterEntered : Event
  /-- Signalled by the pinned hold action once `blockerRelease` has returned to it, as the last thing it does
  before returning: the driver's acknowledgement that the hold item is done rather than merely released. -/
  blockerDone : Event

private def Arm.new : IO Arm := do
  return { before := ← IO.mkRef (none : Option Nat)
           after := ← IO.mkRef (none : Option Nat)
           published := ← IO.mkRef ([] : List Nat)
           faults := ← IO.mkRef (0 : Nat)
           beforeReady := ← Event.new
           afterDone := ← Event.new
           afterEntered := ← Event.new
           blockerDone := ← Event.new }

/-- The common compiled handler body every arm runs: record the carrier its first step fired on, await one
request/reply-shaped handle through `LeanIn.Async.awaitOp`, record the carrier its post-await continuation
runs on, and return an answer. `wrap` is the arm's resume route — the shared path's identity, the entry's
local capability, or a deliberate foreign delivery — so the body and the assertion are one for every arm. -/
async def affinityHandler (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (wrap : LeanIn.Task.Async Unit → LeanIn.Task.Async Unit)
    (gate : LeanIn.Task.Task Unit) (arm : Arm) : Nat := do
  (do arm.before.set (some (← threadNat)); Event.signal arm.beforeReady)
  let _gate : Unit := await (LeanIn.Async.awaitOp push (wrap (LeanIn.Task.Async.await gate)))
  (do arm.after.set (some (← threadNat)); Event.signal arm.afterEntered; Event.signal arm.afterDone)
  return 7

/-- A continuation delivered through the shared inject instead of the entry's capability: the affine service's
negative control. A body handed a `Local` that resumes through the shared route must be rejected by the same
detector that accepts the capability route, exactly as the ordinary service's no-hop path is. -/
private def foreignResume (push : LeanIn.Task.Item → BaseIO Unit) :
    LeanIn.Task.Async Unit → LeanIn.Task.Async Unit :=
  fun op => ⟨fun resume ctx =>
    op.step (fun v ctx' =>
      push (LeanIn.Task.Item.ofDeferred ctx' (fun ctx'' => resume v ctx''))) ctx⟩

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

/-- The carrier that recorded this thread: each carrier adopts its own loop and records itself as that loop's
owner before it takes any work, so a step's thread id maps back to the worker that ran it. -/
private def workerOf (carriers : LeanIn.Runtime.Carriers 256) (tid : Nat) : IO Nat := do
  let observations ← carriers.loopObservations
  match observations.find? (fun o => o.ownerTid == some tid) with
  | some o => return o.workerIndex
  | none => throw (IO.userError "service-affinity: an observed step ran off the started carriers")

/-- **Every carrier's own startup report.** A no-op item on worker `i`'s own pinned lane is taken only by that
carrier, so the event it signals is that carrier's own word that its shift has begun; every lane is written
before the first wait, so no wait can look at a lane nothing was pushed to. It waits on events rather than
reading a counter, so it states no order between the carriers and needs no clock. -/
private def awaitCarriers (e : Ex) (n : Nat) : IO Unit := do
  let events ← (List.range n).mapM (fun _ => Event.new)
  let mut worker := 0
  for ev in events do
    e.pushPinnedRaw worker
      (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction (Event.signal ev))).val
    worker := worker + 1
  for ev in events do
    Event.wait ev

/-! ### Carrier start hook contract — `tests/carrier-start-hook-contract.md`. -/

/-- One observed carrier-start event: its kind (`hook` or `work`), the absolute worker index it was recorded
for, and the thread that recorded it. -/
private abbrev CarrierStartEvent := String × Nat × UInt64

/-- The shared event log both scenarios record into. Every append happens under the one mutex, so the list's
order is the order the recording threads observed, and a waiter is woken from the same critical section that
appended the event its predicate reads. -/
private structure CarrierStartLog where
  events : Std.Mutex (List CarrierStartEvent)
  cv     : Std.Condvar

private def CarrierStartLog.new : IO CarrierStartLog := do
  return { events := ← Std.Mutex.new ([] : List CarrierStartEvent), cv := ← Std.Condvar.new }

/-- Append one event and return the recording thread's id. -/
private def CarrierStartLog.record (log : CarrierStartLog) (kind : String) (worker : Nat) :
    IO UInt64 := do
  let tid ← IO.getTID
  log.events.atomically do
    set ((← get) ++ [(kind, worker, tid)])
    log.cv.notifyAll
  return tid

/-- How many events of one kind the log holds. -/
private def CarrierStartLog.count (log : CarrierStartLog) (kind : String) : IO Nat :=
  log.events.atomically do
    return (← get).countP (fun e => e.1 == kind)

/-- Wait, by the log's own predicate, until `n` events of `kind` have been recorded. No clock is read: the wait
is the event list's condition variable and the predicate re-checks the list under its lock. -/
private def CarrierStartLog.waitFor (log : CarrierStartLog) (kind : String) (n : Nat) : IO Unit :=
  log.events.atomicallyOnce log.cv
    (pred := do return n <= (← get).countP (fun e => e.1 == kind))
    (k := pure ())

/-- Stage one worker-pinned work item on `worker`'s own lane before any carrier exists. The item records the
lane it was queued for — the executor's lane binds it to that worker — and the thread that took it. -/
private def stagePinnedWork (e : Ex) (log : CarrierStartLog) (worker : Nat) : IO Unit :=
  e.pushPinnedRaw worker
    (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction do
      let _ ← log.record "work" worker)).val

/-- **CSH1 — every carrier runs its own start hook before its own queued work.** Three carriers on worker
indices 2–4, one pinned item staged on each lane first. Each hook records its index and thread and waits at the
gate; the control thread opens the gate only after all three arrivals, then waits for all three work records
before it stops and joins. The records are the whole boundary: the shell binds the hook and work records of the
same worker and asserts nothing about cross-worker order. -/
private def carrierStartHookCSH1 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 5
  let log ← CarrierStartLog.new
  let release ← Event.new
  for worker in ([2, 3, 4] : List Nat) do
    stagePinnedWork e log worker
  let carriers ← LeanIn.Runtime.startCarriersWith e 2 3 (fun worker => do
    let _ ← log.record "hook" worker
    Event.wait release)
  -- all three hooks are live at the gate before it opens, so three distinct carrier threads are held together
  log.waitFor "hook" 3
  Event.signal release
  -- each pre-staged lane is drained by its own carrier before the stop
  log.waitFor "work" 3
  carriers.stop
  carriers.join
  let events ← log.events.atomically do return (← get)
  let tids ← carriers.tids
  for (kind, worker, tid) in events do
    IO.println s!"carrierStartHook|scenario=CSH1|event|kind={kind}|worker={worker}|tid={tid}"
  IO.println s!"carrierStartHook|scenario=CSH1|tids|tids={String.intercalate "," (tids.map toString)}"
  return 0

/-- **CSH2 — one throwing start hook fails only its carrier and surfaces through join.** Workers 0, 1 and 2 get
one pinned item each. Every hook records its index and thread; worker 1's then throws the sentinel, while the
siblings wait at the gate. The control thread opens the gate after all three arrivals, waits for the two sibling
work records, stops, and records what `join` raised. The failed carrier's lane is never drained, so a work
record for worker 1 would be the defect the shell checks for. -/
private def carrierStartHookCSH2 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let log ← CarrierStartLog.new
  let release ← Event.new
  let sentinel := "CSH2_HOOK_SENTINEL"
  for worker in ([0, 1, 2] : List Nat) do
    stagePinnedWork e log worker
  let carriers ← LeanIn.Runtime.startCarriersWith e 0 3 (fun worker => do
    let _ ← log.record "hook" worker
    if worker == 1 then
      throw (IO.userError sentinel)
    else
      Event.wait release)
  log.waitFor "hook" 3
  Event.signal release
  log.waitFor "work" 2
  carriers.stop
  let mut joined : Option String := none
  try
    carriers.join
  catch err =>
    joined := some err.toString
  let events ← log.events.atomically do return (← get)
  let tids ← carriers.tids
  for (kind, worker, tid) in events do
    IO.println s!"carrierStartHook|scenario=CSH2|event|kind={kind}|worker={worker}|tid={tid}"
  IO.println s!"carrierStartHook|scenario=CSH2|tids|tids={String.intercalate "," (tids.map toString)}"
  IO.println s!"carrierStartHook|scenario=CSH2|join|error={joined.getD "<none>"}|expected={toString (IO.userError sentinel)}"
  return 0

/-- The `--carrier-start-hook` entry: run `CSH1` or `CSH2`. -/
def carrierStartHookContract (scenario : String) : IO UInt32 := do
  match scenario with
  | "CSH1" => carrierStartHookCSH1
  | "CSH2" => carrierStartHookCSH2
  | _ =>
    IO.eprintln "controls --carrier-start-hook takes CSH1 or CSH2"
    return 2

/-! ### Per-carrier CPU affinity contract — `tests/affinity-contract.md`. -/

/-- One observed affinity event: its kind (`pin` or `spawn`), the thread that recorded it, and the read-back
CPU set rendered as comma-separated decimal indices. -/
private abbrev AffinityEvent := String × UInt64 × String

/-- The shared affinity log both records are appended to, under one mutex, with a waiter woken from the same
critical section that appended the event its predicate reads. -/
private structure AffinityLog where
  events : Std.Mutex (List AffinityEvent)
  cv     : Std.Condvar

private def AffinityLog.new : IO AffinityLog := do
  return { events := ← Std.Mutex.new ([] : List AffinityEvent), cv := ← Std.Condvar.new }

private def renderAffinityCpus (cpus : List Nat) : String :=
  String.intercalate "," (cpus.map toString)

/-- Append one event, recording the thread that ran the read-back. -/
private def AffinityLog.record (log : AffinityLog) (kind : String) (cpus : List Nat) : IO Unit := do
  let tid ← IO.getTID
  log.events.atomically do
    set ((← get) ++ [(kind, tid, renderAffinityCpus cpus)])
    log.cv.notifyAll

/-- Wait, by the log's own predicate, until `n` events of `kind` have been recorded. No clock is read: the wait
is the event list's condition variable and the predicate re-checks the list under its lock. -/
private def AffinityLog.waitFor (log : AffinityLog) (kind : String) (n : Nat) : IO Unit :=
  log.events.atomicallyOnce log.cv
    (pred := do return n <= (← get).countP (fun e => e.1 == kind))
    (k := pure ())

/-- Print the selected scenario's skip record and answer true when the host exposes fewer than two CPUs in its
allowed set (or cannot report the set), so a scenario never silently passes on a single-CPU host. -/
private def affinityHostSkip (scenario : String) : IO Bool := do
  let allowed ← try
      pure (some (← LeanIn.Runtime.Io.getCarrierAffinity))
    catch _ =>
      IO.println s!"carrierAffinity|scenario={scenario}|skip|cpus=0|reason=CPU affinity unavailable"
      pure none
  match allowed with
  | none => return true
  | some cpus =>
    if cpus.length < 2 then
      IO.println s!"carrierAffinity|scenario={scenario}|skip|cpus={cpus.length}|reason=host exposes fewer than 2 CPUs"
      return true
    return false

/-- **AA1 — the verb pins the calling carrier, read-back equality.** One carrier on worker 0 drains a pinned
item pre-staged on its lane; the item sets CPU 0 through the verb and reads the applied set back on the same
thread. The control thread waits for the `pin` record, stops and joins, then prints the carriers' `tids`. -/
private def carrierAffinityAA1 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 5
  let log ← AffinityLog.new
  e.pushPinnedRaw 0
    (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction do
      LeanIn.Runtime.Io.setCarrierAffinity [0]
      let cpus ← LeanIn.Runtime.Io.getCarrierAffinity
      log.record "pin" cpus)).val
  let carriers ← LeanIn.Runtime.startCarriersWith e 0 1 (fun _ => pure ())
  log.waitFor "pin" 1
  carriers.stop
  carriers.join
  let events ← log.events.atomically do return (← get)
  let tids ← carriers.tids
  for (kind, tid, cpus) in events do
    IO.println s!"carrierAffinity|scenario=AA1|{kind}|tid={tid}|cpus={cpus}"
  IO.println s!"carrierAffinity|scenario=AA1|tids|tids={String.intercalate "," (tids.map toString)}"
  return 0

/-- **AA2 — the verb on a non-carrier thread refuses with the typed voice.** No executor and no carrier: the
control thread calls the verb, catches the refusal, and records the predicate result and render beside the
stable expected message. -/
private def carrierAffinityAA2 : IO UInt32 := do
  let mut matched := false
  let mut message := ""
  try
    LeanIn.Runtime.Io.setCarrierAffinity [0]
  catch err =>
    matched := LeanIn.Runtime.Io.isAffinityNoCarrier err
    message := err.toString
  IO.println s!"carrierAffinity|scenario=AA2|refuse|matched={matched}|message={message}|expected={LeanIn.Runtime.Io.affinityNoCarrierMessage}"
  return 0

/-- **AA3 — spawn-time pinning via the start hook option.** Three carriers on workers 0–2 launch through
`startCarriersWith` with `pinnedStartHook [0] hookBody`; each hook body records its own thread and read-back and
holds at the gate while the control thread waits for all three `spawn` records, then stops and joins. -/
private def carrierAffinityAA3 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 5
  let log ← AffinityLog.new
  let release ← Event.new
  let carriers ← LeanIn.Runtime.startCarriersWith e 0 3
    (LeanIn.Runtime.Io.pinnedStartHook [0] (fun _worker => do
      let cpus ← LeanIn.Runtime.Io.getCarrierAffinity
      log.record "spawn" cpus
      Event.wait release))
  log.waitFor "spawn" 3
  Event.signal release
  carriers.stop
  carriers.join
  let events ← log.events.atomically do return (← get)
  let tids ← carriers.tids
  for (kind, tid, cpus) in events do
    IO.println s!"carrierAffinity|scenario=AA3|{kind}|tid={tid}|cpus={cpus}"
  IO.println s!"carrierAffinity|scenario=AA3|tids|tids={String.intercalate "," (tids.map toString)}"
  return 0

/-- The `--carrier-affinity` entry: run `AA1`, `AA2` or `AA3`. -/
def carrierAffinity (scenario : String) : IO UInt32 := do
  match scenario with
  | "AA1" =>
    if ← affinityHostSkip "AA1" then return 0
    carrierAffinityAA1
  | "AA2" =>
    if ← affinityHostSkip "AA2" then return 0
    carrierAffinityAA2
  | "AA3" =>
    if ← affinityHostSkip "AA3" then return 0
    carrierAffinityAA3
  | _ =>
    IO.eprintln "controls --carrier-affinity takes AA1, AA2 or AA3"
    return 2

/-- One arm's service, reduced to the operations the driver calls. The arm fixes the body and the route by
building its own service — `Service.newLocal` for the affine arms, `Service.new` for the ordinary one — so the
driver is the same for every arm and the service shapes stay distinct types. -/
private structure Shell where
  /-- One accept of the arm's single request. -/
  accept : LeanIn.Task.Async LeanIn.Async.Service.AcceptResult
  /-- One drain. -/
  drain : LeanIn.Task.Async Unit
  /-- The outstanding accepted units, read after the drain. -/
  outstanding : IO Nat

private def publishInto (arm : Arm) (res : Nat) : LeanIn.Task.EAsync Unit Unit :=
  LeanIn.Task.EAsync.ofAsync (ε := Unit)
    (LeanIn.Task.Async.ofIO (arm.published.modify (fun xs => xs ++ [res])))

private def faultInto (arm : Arm) (_fault : LeanIn.Async.Service.Fault Unit) : IO Unit :=
  arm.faults.modify (· + 1)

/-- Run one arm on the started carriers and print its record. `build` constructs the arm's own service on the
shared inject, so the ordinary service and the affine one are driven by the same code. The caller waits for the
handler's first step, holds the carrier it fired on behind a gate item on that carrier's pinned lane, and resolves
the awaited handle from the driver's thread through the shared route, fenced behind the waiter.
`sharedContinuation` says where that arm's continuation is delivered: through the shared route, where the driver
waits for the continuation's entry acknowledgement before releasing the held carrier, or onto the held carrier
itself, where it releases first and lets the continuation follow. Either way it waits for the hold item's own
completion acknowledgement before it awaits the continuation. Each submission is observed to completion before the
next is made.

`refusedWorker` selects the refused-fence case and names the carrier it pins and holds: the accept is pushed on
that worker's pinned lane, so the handler's first step is dispatched from that carrier; admission is closed through
the public executor stop before the fence push, and the refusal record names that worker. The accepted path leaves
it unset, holds the handler's carrier, and is otherwise unchanged. The refused path also reads the ordinary
service's own outstanding count after the stop and join, which is the accepted entry's settlement evidence. -/
private def runArm (e : Ex) (carriers : LeanIn.Runtime.Carriers 256) (label : String)
    (sharedContinuation : Bool)
    (build : Arm → LeanIn.Task.Task Unit → IO Shell)
    (refusedWorker : Option Nat := none) : IO Unit := do
  let arm ← Arm.new
  let gateCell ← LeanIn.Task.Join.new (α := Unit)
  let gate : LeanIn.Task.Task Unit := ⟨gateCell, ← LeanIn.Task.Cancel.new⟩
  let shell ← build arm gate
  -- Accept one request through the public entry point, and wait for the accepting computation to report.
  let accepted ← IO.mkRef (none : Option String)
  let acceptedEvent ← Event.new
  let acceptCancel ← LeanIn.Task.Cancel.new
  let acceptComp : LeanIn.Task.Async Unit := do
    let r ← shell.accept
    let text ← LeanIn.Task.Async.ofIO do
      match r with
      | .accepted _ => pure "accepted"
      | .full => pure "full"
      | .closed => pure "closed"
    LeanIn.Task.Async.ofIO do
      accepted.set (some text)
      Event.signal acceptedEvent
  let acceptItem := LeanIn.Task.Item.ofIndexed (some acceptCancel)
    (fun i => LeanIn.Runtime.fired acceptCancel e acceptComp (fun _ _ => pure ()) i)
  match refusedWorker with
  | some worker =>
      -- Pin the accept to the worker the refused arm holds, so the handler's first step is dispatched from
      -- that carrier and the refusal record names the same worker deterministically.
      match ← e.tryPushPinnedRaw worker (LeanIn.Task.Item.sendable acceptItem).val with
      | .accepted => pure ()
      | .refused =>
          throw (IO.userError "service-affinity: the refused-fence accept push was refused")
  | none =>
      match ← e.pushInject (LeanIn.Task.Item.sendable acceptItem) with
      | .ok () => pure ()
      | .error _ => throw (IO.userError "service-affinity: the driver's accept push was refused")
  Event.wait acceptedEvent
  match ← accepted.get with
  | some "accepted" => pure ()
  | other =>
    throw (IO.userError s!"service-affinity: the service refused the request ({other})")
  -- Hold the carrier the handler's first step fired on.
  Event.wait arm.beforeReady
  let some beforeTid ← arm.before.get
    | throw (IO.userError "service-affinity: the handler's first step recorded no carrier")
  let carrierA ← match refusedWorker with
    | some worker => pure worker
    | none => workerOf carriers beforeTid
  let blockerReady ← Event.new
  let blockerRelease ← Event.new
  e.pushPinnedRaw carrierA (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction
    (do Event.signal blockerReady; Event.wait blockerRelease; Event.signal arm.blockerDone))).val
  Event.wait blockerReady
  -- Resolve the awaited handle from the driver's thread through the shared route — the delivery the ordinary
  -- service has always had — then fence that route behind the waiter, so the waiter has been processed before
  -- the held carrier is released.
  LeanIn.Task.Join.resolve gateCell (LeanIn.Runtime.sharedPush e) ()
  let fenceDone ← Event.new
  let refuseFence := refusedWorker.isSome
  if refuseFence then
    -- Close admission through the public stop before the fence push, so the push's admission decision is
    -- made against the published close rather than raced with it.
    e.stop
  match ← e.pushInject (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction (Event.signal fenceDone))) with
  | .ok () =>
      if refuseFence then
        -- The stop was published first, so an accepted fence contradicts the public admission. Release the
        -- held item before failing so the carrier is not left parked in `Event.wait` when the fixture joins.
        Event.signal blockerRelease
        throw (IO.userError "service-affinity: the fence push was accepted after the executor stopped")
      Event.wait fenceDone
  | .error _ =>
      -- Signal the held carrier's release and the driver-side fence gate before the carriers stop: a refused
      -- fence leaves the hold item waiting otherwise, and no fence item will signal `fenceDone`. In the
      -- accepted path this is a setup failure; in the refused path it is the expected outcome.
      Event.signal blockerRelease
      Event.signal fenceDone
      if refuseFence then
        -- The hold item signals `blockerDone` from the held lane once the release has returned to it, so this
        -- acknowledgement is the fixture's evidence that the release precedes the stop and join.
        Event.wait arm.blockerDone
        carriers.stop
        carriers.join
        IO.println s!"serviceAffinityRefusedFence|worker={carrierA}|fence=refused|released=1|joined=1"
        -- The accepted entry is settled: read the ordinary service's own outstanding count after the join.
        let outstanding ← shell.outstanding
        IO.println s!"serviceAffinityFenceOutstanding|outstanding={outstanding}"
        return ()
      else
        throw (IO.userError "service-affinity: the driver's fence push was refused")
  -- The fence proves the waiter was processed; the continuation is a later item. In a shared-route arm the free
  -- carrier takes that item, so acknowledging it before the release settles which carrier runs the continuation
  -- instead of leaving the choice to whoever wins after the held carrier is freed. In the affine arm the
  -- continuation is queued on the held carrier's own lane, so the release has to come first.
  if sharedContinuation then
    Event.wait arm.afterEntered
  Event.signal blockerRelease
  -- The hold item signals `blockerDone` from `A` once the release has returned to it, so the next submission
  -- cannot begin while that item is still in flight on `A`.
  Event.wait arm.blockerDone
  Event.wait arm.afterDone
  -- Drain the entry, then record the relation the assertion binds.
  let drainDone ← Event.new
  let drainCancel ← LeanIn.Task.Cancel.new
  let drainComp : LeanIn.Task.Async Unit := do
    shell.drain
    LeanIn.Task.Async.ofIO (Event.signal drainDone)
  match ← e.pushInject (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofIndexed (some drainCancel)
    (fun i => LeanIn.Runtime.fired drainCancel e drainComp (fun _ _ => pure ()) i))) with
  | .ok () => pure ()
  | .error _ => throw (IO.userError "service-affinity: the driver's drain push was refused")
  Event.wait drainDone
  let some afterTid ← arm.after.get
    | throw (IO.userError "service-affinity: the post-await continuation recorded no carrier")
  let carrierAfter ← workerOf carriers afterTid
  let published ← arm.published.get
  let faults ← arm.faults.get
  let outstanding ← shell.outstanding
  IO.println s!"serviceAffinity|arm={label}|beforeTid={beforeTid}|afterTid={afterTid}|beforeWorker={carrierA}|afterWorker={carrierAfter}|continuationOnHandlerCarrier={carrierAfter == carrierA}|published={published}|faults={faults}|outstanding={outstanding}"

/-- The closed `IO.Error`s the service reports through `Fault.handler`, labelled by the message that names the
closure rather than by the fault's phase: `runEntry`'s missing-capability refusal, the publishing entry's
owner-stop closure, and a refused local continuation. Any other failure stays its own kind. -/
private def serviceFaultKind (fault : LeanIn.Async.Service.Fault Unit) : String :=
  match fault with
  | .publish _ => "other"
  | .handler err =>
    match err with
    | .userError msg =>
        if msg.startsWith "Service.runEntry:" || msg.startsWith "Service.finishOk:" ||
            msg.startsWith "Service.Local.onOwner:" then "closed"
        else "userError"
    | _ => "other"

/-- **A genuinely synthetic publication.** The entry is dispatched from a context built outside the runtime
(`Ctx.unbound`: no executor token and no owner-stop capability), so `runEntry` takes its supported synthetic
branch and `finishOk` publishes on the shared route. The handler returns without awaiting, so the answer is
published inside the entry's first step. `drain` is the acknowledgement that the accepted unit — handler and
publication — has done-counted, which is what makes the read record the settled count rather than a race. -/
private def syntheticPublication (e : Ex) : IO Unit := do
  let published ← IO.mkRef ([] : List Nat)
  let faults ← IO.mkRef (0 : Nat)
  let drained ← Event.new
  let svc ← LeanIn.Async.Service.new
    (LeanIn.Async.Service.Handler.machine fun _ _ done => done.done 7)
    (fun res => LeanIn.Task.EAsync.ofAsync (ε := Unit)
      (LeanIn.Task.Async.ofIO (published.modify (fun xs => xs ++ [res]))))
    (fun _ => faults.modify (· + 1))
    (LeanIn.Runtime.sharedPush e) 4
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel (LeanIn.Runtime.sharedPush e)
  (LeanIn.Async.Service.accept svc ()).step (fun _ _ => pure ()) ctx
  (LeanIn.Async.Service.drain svc).step (fun _ _ => Event.signal drained) ctx
  Event.wait drained
  let publishedValues ← published.get
  let faultCount ← faults.get
  let outstandingCount ← LeanIn.Async.Service.outstanding svc
  IO.println s!"serviceAffinitySynthetic|published={publishedValues}|faults={faultCount}|outstanding={outstandingCount}"

/-- **The missing-capability refusal, staged on its own route.** The accept computation is stepped in a
runtime-shaped context built without the settlement capability: `executorToken` and the runtime's identity lookup
name the firing lane, while `ownerStop` is `none`. `runEntry` refuses that step before either launcher runs a
handler body, so the fault arrives through the existing completion channel and the handler's first step is never
taken. `affine` chooses the `LocalService` route; the refusal precedes both launchers, so the two records differ
only in the route they name. -/
private def noCapabilityPublication (e : Ex) (route : String) (affine : Bool) : IO Unit := do
  let starts ← IO.mkRef (0 : Nat)
  let faults ← IO.mkRef (0 : Nat)
  let kind ← IO.mkRef ""
  let finished ← Event.new
  let recordFault : LeanIn.Async.Service.Fault Unit → IO Unit := fun f => do
    faults.modify (· + 1)
    kind.set (serviceFaultKind f)
    Event.signal finished
  let publish : Nat → LeanIn.Task.EAsync Unit Unit := fun _ => (pure () : LeanIn.Task.EAsync Unit Unit)
  let (acceptComp, outstanding) ←
    if affine then (do
      let svc ← LeanIn.Async.Service.newLocal
        (LeanIn.Async.Service.Handler.machineLocal fun _ _ _ done => do
          starts.modify (· + 1)
          Event.signal finished
          done.done 7)
        publish recordFault (LeanIn.Runtime.sharedPush e) 4
      return (LeanIn.Async.Service.LocalService.accept svc (),
              LeanIn.Async.Service.LocalService.outstanding svc))
    else (do
      let svc ← LeanIn.Async.Service.new
        (LeanIn.Async.Service.Handler.machine fun _ _ done => do
          starts.modify (· + 1)
          Event.signal finished
          done.done 7)
        publish recordFault (LeanIn.Runtime.sharedPush e) 4
      return (LeanIn.Async.Service.accept svc (),
              LeanIn.Async.Service.outstanding svc))
  let cancel ← LeanIn.Task.Cancel.new
  -- A runtime-shaped context whose settlement capability is absent: the executor token and the runtime's
  -- identity lookup name the firing lane, while `ownerStop = none` is exactly what `runEntry` refuses.
  let ctx := LeanIn.Task.Ctx.at cancel
    (fun _ it => LeanIn.Runtime.sharedPush e it) (LeanIn.Runtime.sharedPush e)
    (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
    (LeanIn.Sched.Executor.ownerToken e) {} 0 none none (LeanIn.Runtime.ownerIdentities e)
  acceptComp.step (fun _ _ => pure ()) ctx
  -- Either the refusal settles the entry before any handler body, or a defect that started the handler settles
  -- the wait so the record reports that instead of hanging.
  Event.wait finished
  let startCount ← starts.get
  let faultKind ← kind.get
  let faultCount ← faults.get
  let outstandingCount ← outstanding
  IO.println s!"serviceAffinityNoCap|route={route}|handlerStarts={startCount}|faultKind={faultKind}|faults={faultCount}|outstanding={outstandingCount}"

/-- **A live publication, then a publication held across the owner's close.** The first entry runs with its
handle already resolved, so the same `published` ref and publication callback complete, append 7, and drain: the
record carries a live value before the held case. The second entry is accepted under a typed owner-stop context;
its handler completes and `finishOk` claims `.publishing` and registers the closed settlement, while the
publication parks on the unresolved handle. The accepted unit is read at 1 while it is held; the close then takes
the registration and its closed item is the entry's one settlement — `.publishing -> .done`, one fault,
`outstanding` 0, and no second published value. The late-delivery closure is exercised once while admission is
open, so its acceptance count has a live baseline; resolving the held cell through the same closure after the
close must leave that count unchanged. -/
private def heldPublication : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    awaitCarriers e 1
    let handlerDone ← IO.mkRef (0 : Nat)
    let published ← IO.mkRef ([] : List Nat)
    let faults ← IO.mkRef (0 : Nat)
    let kind ← IO.mkRef ""
    let lateAccepted ← Std.Mutex.new (0 : Nat)
    let publishStarted ← Event.new
    let faulted ← Event.new
    let liveCell ← LeanIn.Task.Join.resolved (α := Unit) ()
    let liveToken ← LeanIn.Task.Cancel.new
    let liveHeld : LeanIn.Task.Task Unit := ⟨liveCell, liveToken⟩
    let heldCell ← LeanIn.Task.Join.new (α := Unit)
    let heldToken ← LeanIn.Task.Cancel.new
    let held : LeanIn.Task.Task Unit := ⟨heldCell, heldToken⟩
    -- One publication callback for both phases: it awaits the handle currently in the slot, appends the answer
    -- through the shared `published` ref, and reports a pending publication only in the held phase.
    let slot ← IO.mkRef liveHeld
    let heldMode ← IO.mkRef false
    let publish : Nat → LeanIn.Task.EAsync Unit Unit := fun res =>
      LeanIn.Task.EAsync.ofAsync (ε := Unit) ⟨fun k ctx => do
        let task ← slot.get
        (LeanIn.Task.Async.await task).step (fun _ ctx' => do
          published.modify (fun xs => xs ++ [res])
          k () ctx') ctx
        if ← heldMode.get then Event.signal publishStarted⟩
    let onFault : LeanIn.Async.Service.Fault Unit → IO Unit := fun f => do
      faults.modify (· + 1)
      kind.set (serviceFaultKind f)
      Event.signal faulted
    -- Live control: the handle is already resolved, so the same callback appends its answer and completes in the
    -- entry's first step. The recorded value is a live publication, not an assumption about the ref.
    let liveSvc ← LeanIn.Async.Service.new
      (LeanIn.Async.Service.Handler.machine fun _ _ done => done.done 7)
      publish onFault (LeanIn.Runtime.sharedPush e) 4
    let liveCancel ← LeanIn.Task.Cancel.new
    let liveCtx := LeanIn.Task.Ctx.unbound liveCancel (LeanIn.Runtime.sharedPush e)
    (LeanIn.Async.Service.accept liveSvc ()).step (fun _ _ => pure ()) liveCtx
    let liveDrained ← Event.new
    (LeanIn.Async.Service.drain liveSvc).step (fun _ _ => Event.signal liveDrained) liveCtx
    Event.wait liveDrained
    let livePublished ← published.get
    -- Held phase: the same callback now awaits the unresolved handle, so the publication is pending when
    -- admission closes.
    slot.set held
    heldMode.set true
    let svc ← LeanIn.Async.Service.new
      (LeanIn.Async.Service.Handler.machine fun _ _ done => do
        handlerDone.set 1
        done.done 7)
      publish onFault (LeanIn.Runtime.sharedPush e) 4
    -- The typed context routes its spawned steps through the inject, so a parked carrier is woken; the entry's
    -- own settlement capability is the executor's for its firing worker.
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let cancel ← LeanIn.Task.Cancel.new
    let heldCtx := LeanIn.Task.Ctx.at cancel (fun _ it => LeanIn.Runtime.sharedPush e it)
      (LeanIn.Runtime.sharedPush e)
      (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
      (LeanIn.Sched.Executor.ownerToken e) {} 0 none (some cap) (LeanIn.Runtime.ownerIdentities e)
    (LeanIn.Async.Service.accept svc ()).step (fun _ _ => pure ()) heldCtx
    Event.wait publishStarted
    -- The accepted unit is counted while its publication is held; the close then settles it.
    let outstandingDuring ← LeanIn.Async.Service.outstanding svc
    -- The late-delivery closure is exercised once while admission is open: its acceptance count must rise, so
    -- the post-close reading has a live baseline rather than an absolute-zero expectation.
    let latePush : LeanIn.Task.Item → BaseIO Unit := fun it => do
      match ← e.pushInject (LeanIn.Task.Item.sendable it) with
      | .ok () => lateAccepted.atomically do set ((← get) + 1)
      | .error _ => pure ()
    latePush (LeanIn.Task.Item.ofAction (pure ()))
    let lateAcceptedBefore ← lateAccepted.atomically do return (← get)
    e.stop
    Event.wait faulted
    let outstandingAfter ← LeanIn.Async.Service.outstanding svc
    -- The same closure resolves the held cell after the close; its acceptance count must not move.
    LeanIn.Task.Join.resolve heldCell latePush ()
    let lateAcceptedAfter ← lateAccepted.atomically do return (← get)
    carriers.stop
    carriers.join
    let doneCount ← handlerDone.get
    let publishedValues ← published.get
    let faultKind ← kind.get
    let faultCount ← faults.get
    IO.println s!"serviceAffinityHeldPublication|handlerDone={doneCount}|livePublished={livePublished}|published={publishedValues}|outstandingDuring={outstandingDuring}|faultKind={faultKind}|faults={faultCount}|lateAcceptedBefore={lateAcceptedBefore}|lateAcceptedAfter={lateAcceptedAfter}|outstanding={outstandingAfter}"
  finally
    carriers.stop
    carriers.join

/-- Fire queued service steps on this thread until the queue is empty or a step throws, returning that throw. -/
private partial def fireQueuedSteps (queue : Std.Mutex (List LeanIn.Task.Item)) : IO (Option IO.Error) := do
  let item? ← queue.atomically do
    let xs : List LeanIn.Task.Item ← get
    match xs with
    | [] => return none
    | it :: rest => set rest; return (some it)
  match item? with
  | none => return none
  | some it =>
      try
        it.fire
        fireQueuedSteps queue
      catch err => return (some err)

/-- **The entry rethrow guard's record.** A genuinely synthetic context steps a service whose handler completes
normally and whose publication fails synchronously: `finishPublish` done-counts the entry and then calls
`onFault`, which throws the sentinel. That throw starts after `Completion.done`, so `finishOk` rethrows it and
`runEntry`'s guard rethrows it again instead of converting it into a second terminal. The steps run on this
thread through a caller-owned push, so the throw is caught at its own boundary; the record carries the caught
error and the settled count. -/
private def rethrowGuardRecord : IO Unit := do
  let sentinel := "SA1_RETHROW_GUARD_SENTINEL"
  let faults ← IO.mkRef (0 : Nat)
  let kind ← IO.mkRef ""
  let queue ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  let push : LeanIn.Task.Item → BaseIO Unit := fun it =>
    queue.atomically do set ((← get) ++ [it])
  let svc ← LeanIn.Async.Service.new
    (LeanIn.Async.Service.Handler.machine fun _ _ done => done.done 7)
    (fun _ => (LeanIn.Task.EAsync.fail () : LeanIn.Task.EAsync Unit Unit))
    (fun f => do
      faults.modify (· + 1)
      kind.set (match f with
        | .publish _ => "publish"
        | .handler _ => "handler")
      throw (IO.userError sentinel))
    push 4
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel push
  (LeanIn.Async.Service.accept svc ()).step (fun _ _ => pure ()) ctx
  let caught ← fireQueuedSteps queue
  let propagated := match caught with
    | some (.userError msg) => if msg == sentinel then 1 else 0
    | _ => 0
  let errorText := match caught with
    | some err => toString err
    | none => "<none>"
  let faultKind ← kind.get
  let faultCount ← faults.get
  let outstandingCount ← LeanIn.Async.Service.outstanding svc
  IO.println s!"serviceAffinityRethrowGuard|propagated={propagated}|error={errorText}|faultKind={faultKind}|faults={faultCount}|outstanding={outstandingCount}"

/-- **The typed `finishOk` catch's record, with a same-reporter Fault control.** Two entries on one service,
one reporter and one `faults` ref. The first entry's publication reports a known application fault through
`onFault`, so the positive control increments the counter. The second entry's publication calls its result
continuation synchronously — the commit queues the accepted result item on the owner's lane — and then throws the
sentinel; `finishOk`'s callback-started guard and `runEntry`'s guard rethrow it, so the sentinel reaches this
thread. The queued result item is then taken and fired: it claims the publishing phase once, settles the entry,
and reports no fault. The record carries the sentinel, the counter immediately before the second entry and after
it, the delta, and the settled count. -/
private def commitRethrowRecord : IO Unit := do
  let sentinel := "SA1_COMMIT_RETHROW_SENTINEL"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
  let faults ← IO.mkRef (0 : Nat)
  let publishCalls ← IO.mkRef (0 : Nat)
  let queue ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  let push : LeanIn.Task.Item → BaseIO Unit := fun it =>
    queue.atomically do set ((← get) ++ [it])
  -- Publication call 0 is the positive Fault (an application publication error); call 1 is the
  -- commit-then-throw case; later calls are the committed continuation's normal publication.
  let publish : Nat → LeanIn.Task.EAsync Unit Unit := fun _ =>
    ⟨fun k ctx => do
      let n ← publishCalls.modifyGet fun n => (n, n + 1)
      if n == 0 then
        k (.error ()) ctx
      else if n == 1 then
        k (.ok ()) ctx
        throw (IO.userError sentinel)
      else
        k (.ok ()) ctx⟩
  let svc ← LeanIn.Async.Service.new
    (LeanIn.Async.Service.Handler.machine fun _ _ done => done.done 7)
    publish
    (fun _ => faults.modify (· + 1))
    push 4
  let cancel ← LeanIn.Task.Cancel.new
  -- A caller-built context naming the executor, with the typed owner-stop capability for its firing worker and
  -- the runtime's identity-only lookup for the firing lane (never an OwnerStop-derived identity).
  let ctx := LeanIn.Task.Ctx.at cancel (fun _ it => push it) push
    (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
    (LeanIn.Sched.Executor.ownerToken e) {} 0 none (some cap) (LeanIn.Runtime.ownerIdentities e)
  -- Fire queued service steps, alternating with the owner lane until a step throws or both are empty.
  let drive : IO (Option IO.Error) := do
    let caught ← IO.mkRef (none : Option IO.Error)
    let mut go := true
    while go do
      let queued ← fireQueuedSteps queue
      match queued with
      | some err =>
          caught.set (some err)
          go := false
      | none =>
          match ← e.takeFor 0 with
          | some it => it.fire
          | none => go := false
    caught.get
  let serveLane : IO Unit := do
    let mut drained := false
    while !drained do
      match ← e.takeFor 0 with
      | some it => it.fire
      | none => drained := true
  -- Positive control: the same service, handler and reporter; the publication fails, so the reporter increments.
  (LeanIn.Async.Service.accept svc ()).step (fun _ _ => pure ()) ctx
  let _ ← drive
  serveLane
  let faultsBefore ← faults.get
  -- The commit-then-throw case on the same service and reporter.
  (LeanIn.Async.Service.accept svc ()).step (fun _ _ => pure ()) ctx
  let caught ← drive
  serveLane
  let faultsAfter ← faults.get
  let propagated := match caught with
    | some (.userError msg) => if msg == sentinel then 1 else 0
    | _ => 0
  let errorText := match caught with
    | some err => toString err
    | none => "<none>"
  let commitFaultDelta := faultsAfter - faultsBefore
  let outstandingCount ← LeanIn.Async.Service.outstanding svc
  IO.println s!"serviceAffinityCommitRethrow|propagated={propagated}|error={errorText}|faultsBefore={faultsBefore}|faultsAfter={faultsAfter}|commitFaultDelta={commitFaultDelta}|outstanding={outstandingCount}"

/-- **S1 — a service handler's post-await continuation stays on its carrier.** Actor: the `controls`
executable on two runtime carriers. Boundary: `lake exe controls --service-affinity-contract SA1`. The three arms
run in one process on one executor: the affine service's `LocalHandler` resuming through the capability it was
handed, the ordinary service's `Handler.machine` with no local hop, and the affine service's handler resuming
through the shared inject instead. The shell fixture asserts the relation between `beforeWorker` and
`afterWorker` per arm and that every arm published the handler's answer, reported no fault, and drained with
nothing outstanding.

Four accepted-entry controls follow the arms, each printing its own one-line record: a genuinely synthetic
publication (`Ctx.unbound`, so `runEntry`'s supported synthetic branch and `finishOk`'s shared publish run), the
missing-capability refusal on the ordinary and the affine route (a runtime context with `executorToken` set and
`ownerStop` removed, so the refusal precedes either handler body), and a held publication (a live publication
first completes through the same `published` ref and callback, then a second entry holds its publication while
`outstanding` reads 1; the close takes the publishing registration, settles the entry once, leaves `outstanding`
0 and adds no second value, and the late-delivery closure keeps the same acceptance count it reached while
admission was open). A fifth record steps the synthetic publication path with a publication that
fails and an `onFault` that throws the sentinel: the entry done-counts before the reporter runs, and the
reporter's error reaches the stepping caller unchanged through `finishOk` and `runEntry`'s guard. A sixth runs a
typed owner-stop context whose publication commits its result and then throws: the catch rethrows, and the
committed result item is served and settles the entry once with no fault.

After those controls, a refused-fence arm pins and holds the second started carrier, resolves the awaited handle,
then closes admission through the public executor stop before its fence push. The push must answer the typed
refusal; the held item's release is acknowledged on the held lane before the carriers are stopped and joined, and
the fixture prints `serviceAffinityRefusedFence|worker=1|fence=refused|released=1|joined=1` followed by the
accepted entry's `serviceAffinityFenceOutstanding` count. An accepted fence after the stop, or a refused-fence arm
that does not observe a refusal, fails the selector. -/
def serviceAffinityContract : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  try
    awaitCarriers e 2
    let observations ← carriers.loopObservations
    let started := observations.filterMap fun o => o.ownerTid.map (fun t => (o.workerIndex, t))
    match started with
    | (w0, t0) :: (w1, t1) :: _ =>
      if t0 == t1 then
        throw (IO.userError "service-affinity: the two carriers recorded one thread id")
      let caller ← threadNat
      IO.println s!"serviceAffinityActors|worker0Index={w0}|worker0Tid={t0}|worker1Index={w1}|worker1Tid={t1}|callerTid={caller}"
      runArm e carriers "candidate" false (fun arm gate => do
        let svc ← LeanIn.Async.Service.newLocal
          (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done =>
            affinityHandler.run () push (LeanIn.Async.Service.Local.onOwner cap) gate arm done)
          (publishInto arm) (faultInto arm) (LeanIn.Runtime.sharedPush e) 4
        return { accept := LeanIn.Async.Service.LocalService.accept svc ()
                 drain := LeanIn.Async.Service.LocalService.drain svc
                 outstanding := LeanIn.Async.Service.LocalService.outstanding svc })
      runArm e carriers "baseline" true (fun arm gate => do
        let svc ← LeanIn.Async.Service.new
          (LeanIn.Async.Service.Handler.machine fun push _acc done =>
            affinityHandler.run () push id gate arm done)
          (publishInto arm) (faultInto arm) (LeanIn.Runtime.sharedPush e) 4
        return { accept := LeanIn.Async.Service.accept svc ()
                 drain := LeanIn.Async.Service.drain svc
                 outstanding := LeanIn.Async.Service.outstanding svc })
      runArm e carriers "foreign" true (fun arm gate => do
        -- The affine service, with a body that delivers its continuation through the shared inject instead of
        -- the capability it was handed: the same detector has to reject it.
        let svc ← LeanIn.Async.Service.newLocal
          (LeanIn.Async.Service.Handler.machineLocal fun _cap push _acc done =>
            affinityHandler.run () push (foreignResume push) gate arm done)
          (publishInto arm) (faultInto arm) (LeanIn.Runtime.sharedPush e) 4
        return { accept := LeanIn.Async.Service.LocalService.accept svc ()
                 drain := LeanIn.Async.Service.LocalService.drain svc
                 outstanding := LeanIn.Async.Service.LocalService.outstanding svc })
      -- The accepted-entry controls staged on the public surface: a genuinely synthetic publication, the
      -- missing-capability refusal on both routes, and a publication held across the owner's close. The
      -- synthetic and no-capability arms use this executor; the held-publication arm builds its own one-carrier
      -- executor so its close is not this run's stop.
      syntheticPublication e
      noCapabilityPublication e "ordinary" false
      noCapabilityPublication e "affine" true
      heldPublication
      rethrowGuardRecord
      commitRethrowRecord
      -- **Refused fence after a public stop.** The same two-carrier arm setup as the accepted arms, but the
      -- second started carrier is pinned and held: its accept item is pushed on that worker's lane so the
      -- handler's first step is dispatched from that carrier, the hold is staged, and the awaited handle is
      -- resolved before admission is closed through the public stop; only then is the fence push attempted. The
      -- push must answer the typed refusal; the `.error` branch releases the hold item and waits for the held
      -- lane's own completion acknowledgement, so the caller can stop and join without a parked worker and record
      -- the refusal with the release-before-join ordering.
      runArm e carriers "refused" false (fun arm gate => do
        let svc ← LeanIn.Async.Service.new
          (LeanIn.Async.Service.Handler.machine fun push _acc done =>
            affinityHandler.run () push id gate arm done)
          (publishInto arm) (faultInto arm) (LeanIn.Runtime.sharedPush e) 4
        return { accept := LeanIn.Async.Service.accept svc ()
                 drain := LeanIn.Async.Service.drain svc
                 outstanding := LeanIn.Async.Service.outstanding svc }) (some w1)
      return 0
    | _ => throw (IO.userError "service-affinity: fewer than two carriers started")
  finally
    carriers.stop
    carriers.join

end ServiceAffinity

/-! ### Stop-drain `Local.onOwner` records — `tests/stop-drain-contract.sh` SD28/SD29/SD30.

Selected as `controls --stop-drain-contract SD28`, `SD29` or `SD30`. They are not part of the
service-affinity selector and print no `serviceAffinity` record. -/

namespace StopDrain

/-- A typed context whose spawned steps take the shared inject, so a parked carrier is woken; the entry's
settlement capability is the executor's for its firing worker. -/
private def typedInjectCtx (e : LeanIn.Sched.Executor LeanIn.Task.Item 256)
    (cap : LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item)
    (cancel : LeanIn.Task.Cancel) : LeanIn.Task.Ctx :=
  LeanIn.Task.Ctx.at cancel (fun _ it => LeanIn.Runtime.sharedPush e it)
    (LeanIn.Runtime.sharedPush e)
    (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
    (LeanIn.Sched.Executor.ownerToken e) {} 0 none (some cap) (LeanIn.Runtime.ownerIdentities e)

/-- Serve every item the executor's lanes hold. -/
private def serveLane (e : LeanIn.Sched.Executor LeanIn.Task.Item 256) : IO Unit := do
  let mut drained := false
  while !drained do
    match ← e.takeFor 0 with
    | some it => it.fire
    | none => drained := true

/-- **SD30 — a deferred callback-then-throw on a second `Local.onOwner`.** Two entries on one LocalService and
reporter. The first entry fails its handler, calibrating the fault counter. The second entry's first successful
`Local.onOwner` (an immediate operation) commits its continuation, which is the deferred resume. In that resumed
step a second `Local.onOwner` invokes its callback — committing the continuation item while admission is still
open — and then throws. No stop is involved and no local catch is taken: the shell's resumed-step report surfaces
the sentinel once through `onFault`, and the second committed continuation publishes once. The record carries the
continuation and publication counts, the fault counter before and after the case, the case's delta, whether the
exact sentinel was reported, and the settled count. -/
private def localCallbackThrow : IO Unit := do
  let sentinel := "SD30_CALLBACK_SENTINEL"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    ServiceAffinity.awaitCarriers e 1
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let mode ← IO.mkRef (0 : Nat)
    let continuations ← IO.mkRef (0 : Nat)
    let publications ← IO.mkRef (0 : Nat)
    let faults ← IO.mkRef (0 : Nat)
    let sawSentinel ← IO.mkRef false
    let faulted ← ServiceAffinity.Event.new
    -- First of: the committed continuation (candidate) or the public carrier join result (d2bc, where the
    -- escaping op sentinel ends the carrier and no continuation runs). Neither path waits on a lost continuation.
    let outcome ← Std.Mutex.new (none : Option Unit)
    let outcomeCv ← Std.Condvar.new
    let mark : IO Unit := outcome.atomically do
      if (← get).isNone then
        set (some ())
        outcomeCv.notifyAll
    let onFault : LeanIn.Async.Service.Fault Unit → IO Unit := fun f => do
      faults.modify (· + 1)
      match f with
      | .handler err => if toString err == sentinel then sawSentinel.set true
      | .publish _ => pure ()
      ServiceAffinity.Event.signal faulted
    let svc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
        let m ← mode.modifyGet fun n => (n, n + 1)
        if m == 0 then
          done.fail (IO.userError "SD30_POSITIVE_FAULT")
        else
          -- The first onOwner commits a continuation; the deferred resume invokes a second onOwner whose
          -- callback commits and then throws.
          let firstOp : LeanIn.Task.Async Unit := ⟨fun k ctx => k () ctx⟩
          let throwOp : LeanIn.Task.Async Unit := ⟨fun k ctx => do
            k () ctx
            throw (IO.userError sentinel)⟩
          LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap firstOp)
            (fun (_ : Unit) => do
              LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap throwOp)
                (fun (_ : Unit) => do
                  continuations.modify (· + 1)
                  done.done 7
                  mark)))
      (fun _ => ⟨fun k ctx => do
        publications.modify (· + 1)
        k (.ok ()) ctx⟩)
      onFault (LeanIn.Runtime.sharedPush e) 4
    -- Positive calibration on the same service and reporter.
    let positiveCancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap positiveCancel)
    ServiceAffinity.Event.wait faulted
    let faultsBefore ← faults.get
    -- The callback-then-throw case: the commit is accepted, the throw is reported once, the continuation
    -- publishes. Admission stays open throughout. The join watcher races the continuation so the d2bc path
    -- emits a record from the carrier's escaping exception instead of timing out.
    let escaped ← IO.mkRef (none : Option String)
    let runCase : IO Unit := do
      let _ ← IO.asTask (do
        try
          carriers.join
          mark
        catch _ => mark)
      let caseCancel ← LeanIn.Task.Cancel.new
      (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
        (typedInjectCtx e cap caseCancel)
      outcome.atomicallyOnce outcomeCv (pred := do return (← get).isSome) (k := pure ())
      carriers.stop
      try carriers.join catch _ => pure ()
    try
      runCase
    catch err =>
      escaped.set (some (toString err))
    let continuationsRan ← continuations.get
    let publicationsRan ← publications.get
    let faultsAfter ← faults.get
    let sentinelSeen ← sawSentinel.get
    let sentinelReported := if sentinelSeen then 1 else 0
    let caseFaults := faultsAfter - faultsBefore
    let outstandingCount ← LeanIn.Async.Service.LocalService.outstanding svc
    carriers.stop
    try carriers.join catch _ => pure ()
    match ← escaped.get with
    | some e => IO.eprintln s!"SD30 escaped carrier error: {e}"
    | none => pure ()
    IO.println s!"sd|scenario=SD30|continuationsRan={continuationsRan}|publicationsRan={publicationsRan}|faultsBefore={faultsBefore}|faultsAfter={faultsAfter}|caseFaults={caseFaults}|sentinelReported={sentinelReported}|outstanding={outstandingCount}|done=1"
  finally
    carriers.stop
    try carriers.join catch _ => pure ()

/-- **SD29 commit-wins — the pre-callback error is the queued terminal.** The operation throws before it invokes
its callback. `Local.onOwner` commits the exact error as the entry's terminal item through the same registration
and records the terminal claim; `runEntry` returns silently, so the queued item is the sole report. The caller
fires the service's steps itself, then serves the queued item: its failure channel reports the exact error once
and the entry settles. -/
private def localOwnerThrowCommitWins : IO Unit := do
  let sentinel := "SD29_OP_STEP_SENTINEL"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
  let faults ← IO.mkRef (0 : Nat)
  let kind ← IO.mkRef ""
  let faultErr ← IO.mkRef (none : Option IO.Error)
  let queue ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  let push : LeanIn.Task.Item → BaseIO Unit := fun it =>
    queue.atomically do set ((← get) ++ [it])
  let holdCell ← LeanIn.Task.Join.new (α := Unit)
  let holdToken ← LeanIn.Task.Cancel.new
  let hold : LeanIn.Task.Task Unit := ⟨holdCell, holdToken⟩
  let svc ← LeanIn.Async.Service.newLocal
    (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
      let op : LeanIn.Task.Async Unit := ⟨fun _ _ => throw (IO.userError sentinel)⟩
      -- The caller catches the onOwner rethrow and stays parked, so only the committed terminal can settle.
      try
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap op)
          (fun (_ : Unit) => done.done 7)
      catch _ =>
        LeanIn.Async.awaitOp push (LeanIn.Task.Async.await hold)
          (fun (_ : Unit) => done.done 7))
    (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
    (fun f => do
      faults.modify (· + 1)
      kind.set (ServiceAffinity.serviceFaultKind f)
      match f with
      | .handler err => faultErr.set (some err)
      | .publish _ => pure ())
    push 4
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.at cancel (fun _ it => push it) push
    (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
    (LeanIn.Sched.Executor.ownerToken e) {} 0 none (some cap) (LeanIn.Runtime.ownerIdentities e)
  (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ()) ctx
  let _ ← ServiceAffinity.fireQueuedSteps queue
  serveLane e
  let faultCount ← faults.get
  let faultKind ← kind.get
  let caught ← faultErr.get
  let errorText := match caught with
    | some err => toString err
    | none => "<none>"
  let outstandingCount ← LeanIn.Async.Service.LocalService.outstanding svc
  IO.println s!"sd|scenario=SD29|arm=commitWins|faultKind={faultKind}|error={errorText}|faults={faultCount}|outstanding={outstandingCount}|done=1"

/-- **SD29 stop-wins — the close's queued item is the sole terminal.** The gated operation signals, waits, and
throws after the controller closes admission. `Local.onOwner`'s error commit is refused by the retired
registration; the close's queued closed item is the only terminal. `runEntry` returns silently, and the item's
failure channel reports the closed error once. -/
private def localOwnerThrowStopWins : IO Unit := do
  let sentinel := "SD29_OP_STEP_SENTINEL"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    ServiceAffinity.awaitCarriers e 1
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let faults ← IO.mkRef (0 : Nat)
    let kind ← IO.mkRef ""
    let terminalSeen ← ServiceAffinity.Event.new
    let started ← ServiceAffinity.Event.new
    let release ← ServiceAffinity.Event.new
    let holdCell ← LeanIn.Task.Join.new (α := Unit)
    let holdToken ← LeanIn.Task.Cancel.new
    let hold : LeanIn.Task.Task Unit := ⟨holdCell, holdToken⟩
    let svc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
        let op : LeanIn.Task.Async Unit := ⟨fun _ _ => do
          ServiceAffinity.Event.signal started
          ServiceAffinity.Event.wait release
          throw (IO.userError sentinel)⟩
        -- The caller catches the onOwner rethrow, signals the terminal observation on the inject (served after
        -- any pinned closed item), and stays parked, so only a queued terminal can settle the entry.
        try
          LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap op)
            (fun (_ : Unit) => done.done 7)
        catch _ =>
          -- Signalled directly so the d2bc caught path (no OwnerStop terminal) is still observed after the
          -- close; the candidate's fault path signals the same event.
          ServiceAffinity.Event.signal terminalSeen
          LeanIn.Async.awaitOp push (LeanIn.Task.Async.await hold)
            (fun (_ : Unit) => done.done 7))
      (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
      (fun f => do
        faults.modify (· + 1)
        kind.set (ServiceAffinity.serviceFaultKind f)
        ServiceAffinity.Event.signal terminalSeen)
      (LeanIn.Runtime.sharedPush e) 4
    let cancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap cancel)
    ServiceAffinity.Event.wait started
    e.stop
    ServiceAffinity.Event.signal release
    ServiceAffinity.Event.wait terminalSeen
    carriers.stop
    carriers.join
    let faultCount ← faults.get
    let faultKind ← kind.get
    let outstandingCount ← LeanIn.Async.Service.LocalService.outstanding svc
    carriers.stop
    carriers.join
    IO.println s!"sd|scenario=SD29|arm=stopWins|faultKind={faultKind}|faults={faultCount}|outstanding={outstandingCount}|done=1"
  finally
    carriers.stop
    carriers.join

/-- **SD28 — the held accepted `Local.onOwner` across the stop, with a same-counter positive control.** The
affine entry awaits through `Local.onOwner` an operation that parks on a held handle. The close takes the
registered local settlement while the callback is held: its closed item fails the accepted entry through the
local closure error, exactly once. Releasing the held handle afterwards runs the result callback, whose commit is
refused, so the handler's continuation is not queued. The positive control runs a normal `Local.onOwner` through
the same continuation counter before the held phase. -/
private def localOwnerStop : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    ServiceAffinity.awaitCarriers e 1
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let continuations ← IO.mkRef (0 : Nat)
    let faults ← IO.mkRef (0 : Nat)
    let kind ← IO.mkRef ""
    let faulted ← ServiceAffinity.Event.new
    let onFault : LeanIn.Async.Service.Fault Unit → IO Unit := fun f => do
      faults.modify (· + 1)
      kind.set (ServiceAffinity.serviceFaultKind f)
      ServiceAffinity.Event.signal faulted
    let publish : Nat → LeanIn.Task.EAsync Unit Unit := fun _ =>
      (pure () : LeanIn.Task.EAsync Unit Unit)
    let positiveContinued ← ServiceAffinity.Event.new
    let positiveSvc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
        let op : LeanIn.Task.Async Unit := ⟨fun k ctx => k () ctx⟩
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap op) (fun (_ : Unit) => do
          continuations.modify (· + 1)
          ServiceAffinity.Event.signal positiveContinued
          done.done 7))
      publish onFault (LeanIn.Runtime.sharedPush e) 4
    let positiveCancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept positiveSvc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap positiveCancel)
    ServiceAffinity.Event.wait positiveContinued
    let positiveDrained ← ServiceAffinity.Event.new
    let positiveDrainCancel ← LeanIn.Task.Cancel.new
    let positiveDrainCtx := LeanIn.Task.Ctx.unbound positiveDrainCancel (LeanIn.Runtime.sharedPush e)
    (LeanIn.Async.Service.LocalService.drain positiveSvc).step
      (fun _ _ => ServiceAffinity.Event.signal positiveDrained) positiveDrainCtx
    ServiceAffinity.Event.wait positiveDrained
    let continuationsBefore ← continuations.get
    let heldCell ← LeanIn.Task.Join.new (α := Unit)
    let heldToken ← LeanIn.Task.Cancel.new
    let held : LeanIn.Task.Task Unit := ⟨heldCell, heldToken⟩
    let opRegistered ← ServiceAffinity.Event.new
    let heldSvc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
        let op : LeanIn.Task.Async Unit := ⟨fun k ctx => do
          (LeanIn.Task.Async.await held).step k ctx
          ServiceAffinity.Event.signal opRegistered⟩
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap op) (fun (_ : Unit) => do
          continuations.modify (· + 1)
          done.done 7))
      publish onFault (LeanIn.Runtime.sharedPush e) 4
    let heldCancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept heldSvc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap heldCancel)
    ServiceAffinity.Event.wait opRegistered
    e.stop
    -- Quiesce the carrier: the candidate's queued closed terminal settles here; the d2bc shell has none.
    carriers.stop
    carriers.join
    let liveQ ← Std.Mutex.new ([] : List LeanIn.Task.Item)
    let livePush : LeanIn.Task.Item → BaseIO Unit := fun it =>
      liveQ.atomically do set ((← get) ++ [it])
    LeanIn.Task.Join.resolve heldCell livePush ()
    let _ ← ServiceAffinity.fireQueuedSteps liveQ
    let continuationsAfter ← continuations.get
    let faultKind ← kind.get
    let faultCount ← faults.get
    let outstandingCount ← LeanIn.Async.Service.LocalService.outstanding heldSvc
    IO.println s!"sd|scenario=SD28|faultKind={faultKind}|faults={faultCount}|continuationsBefore={continuationsBefore}|continuationsAfter={continuationsAfter}|outstanding={outstandingCount}|done=1"
  finally
    carriers.stop
    carriers.join

private class OwnerStopMatchResult (α : Type) where
  toBaseIO : α → BaseIO (Option Bool)

private instance : OwnerStopMatchResult (Option Bool) where
  toBaseIO value := pure value

private instance : OwnerStopMatchResult (BaseIO (Option Bool)) where
  toBaseIO value := value

private def ownerStopMatchIO {α : Type} [OwnerStopMatchResult α] (value : α) : BaseIO (Option Bool) :=
  OwnerStopMatchResult.toBaseIO value

/-- **SD31 — the `Ctx.at` identity map is validated per firing key and owner origin.** The identity-map
readings retain their executor-token and firing-index checks. A real worker-1 carrier supplies the registered
positive control; the same runtime capability on the unregistered caller must not claim its lane. A separate
context with no settlement capability observes only the retained identity. -/
private def forgedWorkerRecord : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let e2 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let cancel ← LeanIn.Task.Cancel.new
  let noop : LeanIn.Task.Item → BaseIO Unit := fun _ => pure ()
  let ownerCap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 1)
  let mk (ownerStop : Option (LeanIn.Sched.Executor.OwnerStop LeanIn.Task.Item))
      (identities : Nat → Option LeanIn.Sched.Executor.WorkerId) : LeanIn.Task.Ctx :=
    LeanIn.Task.Ctx.at cancel (fun _ it => noop it) noop
      (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
      (LeanIn.Sched.Executor.ownerToken e) {} 1 none ownerStop identities
  let validIds := fun j => if j == 1 then some (LeanIn.Sched.Executor.workerId e 1) else none
  let valid := mk (some ownerCap) validIds
  let wrongIndex := mk (some ownerCap)
    (fun j => if j == 1 then some (LeanIn.Sched.Executor.workerId e 0) else none)
  let wrongToken := mk (some ownerCap)
    (fun j => if j == 1 then some (LeanIn.Sched.Executor.workerId e2 1) else none)
  let identityOnly := mk none validIds
  let laneText (c : LeanIn.Task.Ctx) : String :=
    match c.currentOwnerLane? with
    | some (_, i) => s!"some:{i}"
    | none => "none"
  let validToken := match valid.currentOwnerLane? with
    | some (t, _) =>
        if LeanIn.Sched.Executor.OwnerToken.same t (LeanIn.Sched.Executor.ownerToken e) then 1 else 0
    | none => 0
  let stopMatchText : Option Bool → String
    | some true => "some:true"
    | some false => "some:false"
    | none => "none"
  let matchLock ← Std.BaseMutex.new
  let matchCv ← Std.Condvar.new
  let registeredResult ← IO.mkRef (none : Option (Option Bool))
  let registeredStep : LeanIn.Task.Async Unit := ⟨fun k ctx => do
    let value ← ownerStopMatchIO (ctx.matchesCurrentOwnerStop ownerCap)
    Std.BaseMutex.lock matchLock
    registeredResult.set (some value)
    Std.Condvar.notifyAll matchCv
    Std.BaseMutex.unlock matchLock
    k () ctx⟩
  let carriers ← LeanIn.Runtime.startCarriersFrom e 1 1
  try
    let handle := LeanIn.Runtime.handle e
    let _ ← LeanIn.Runtime.Handle.spawn handle LeanIn.Runtime.Priority.normal registeredStep
    Std.BaseMutex.lock matchLock
    Std.Condvar.waitUntil matchCv matchLock (do return (← registeredResult.get).isSome)
    let registeredValue ← registeredResult.get
    Std.BaseMutex.unlock matchLock
    let validStopMatch ← match registeredValue with
      | some value => pure (stopMatchText value)
      | none => throw (IO.userError "SD31 setup: the worker-1 match control produced no value")
    let unregisteredCapMatch ← ownerStopMatchIO (valid.matchesCurrentOwnerStop ownerCap)
    let identityOnlyMatch :=
      match identityOnly.currentOwnerLane? with
      | some (token, lane) =>
          if LeanIn.Sched.Executor.OwnerToken.same token (LeanIn.Sched.Executor.ownerToken e) &&
              lane == 1 then "some:true" else "some:false"
      | none => "none"
    let alteredToken := { valid with executorToken := some (LeanIn.Sched.Executor.ownerToken e2) }
    let clearedToken := { valid with executorToken := none }
    let alteredTokenMatch ← ownerStopMatchIO (alteredToken.matchesCurrentOwnerStop ownerCap)
    let clearedTokenMatch ← ownerStopMatchIO (clearedToken.matchesCurrentOwnerStop ownerCap)
    IO.println s!"sd|scenario=SD31|worker={valid.worker}|validLane={laneText valid}|wrongIndexLane={laneText wrongIndex}|wrongTokenLane={laneText wrongToken}|validToken={validToken}|validStopMatch={validStopMatch}|unregisteredCapMatch={stopMatchText unregisteredCapMatch}|identityOnlyMatch={identityOnlyMatch}|alteredTokenMatch={stopMatchText alteredTokenMatch}|clearedTokenMatch={stopMatchText clearedTokenMatch}|done=1"
  finally
    carriers.stop
    carriers.join

/-- **SD32 — a resumed LocalService `Local.onOwner` reports through a throwing reporter.** The first successful
`Local.onOwner` commits a continuation; its deferred resume invokes a second `Local.onOwner` whose operation calls
its callback (committing the continuation) and then throws. The shell's resumed-step report invokes `onFault`,
which increments once and throws `SD32_REPORTER_THROW_SENTINEL`. The throw leaves the resumed step and ends the
carrier, so the public `Carriers.join` boundary surfaces that exact exception. The entry is fatal
(`outstanding = 1`): the carrier dies at the reporter throw before the committed continuation item runs. The
record carries the reporter's invocation count, the exact boundary error, and the observed outstanding count. -/
private def reporterThrowRecord : IO Unit := do
  let reporterSentinel := "SD32_REPORTER_THROW_SENTINEL"
  let opSentinel := "SD32_OP_STEP_SENTINEL"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    ServiceAffinity.awaitCarriers e 1
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let calls ← IO.mkRef (0 : Nat)
    let svc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
        let firstOp : LeanIn.Task.Async Unit := ⟨fun k ctx => k () ctx⟩
        let throwOp : LeanIn.Task.Async Unit := ⟨fun k ctx => do
          k () ctx
          throw (IO.userError opSentinel)⟩
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap firstOp)
          (fun (_ : Unit) => do
            LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap throwOp)
              (fun (_ : Unit) => done.done 7)))
      (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
      (fun _ => do
        calls.modify (· + 1)
        throw (IO.userError reporterSentinel))
      (LeanIn.Runtime.sharedPush e) 4
    let cancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap cancel)
    let observed ← IO.mkRef (none : Option IO.Error)
    try
      carriers.join
    catch err => observed.set (some err)
    let callCount ← calls.get
    let caught ← observed.get
    let errorText := match caught with
      | some err => toString err
      | none => "<none>"
    let outstandingCount ← LeanIn.Async.Service.LocalService.outstanding svc
    IO.println s!"sd|scenario=SD32|onFaultCalls={callCount}|error={errorText}|outstanding={outstandingCount}|done=1"
  finally
    carriers.stop
    try carriers.join catch _ => pure ()

/-- **SD35 - two same-entry `Local.onOwner` registrations pending before either callback.** The handler starts
both registrations, then blocks on the release gate; only then does the driver resolve both held cells and fire
their callback attempts on its own route. Both callbacks run before the carrier is released, so the first
deferred continuation item cannot be scheduled before the second callback - the shared-claim bug cannot be
masked by a scheduling race. The delivery of each attempt is recorded, then the carrier is released and the
entry settles through the handler's own completion; the record carries the two attempt outcomes, both
continuation counters, and the settled count. -/
private def twoOwnerPendingRecord : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    ServiceAffinity.awaitCarriers e 1
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let h1Cell ← LeanIn.Task.Join.new (α := Nat)
    let h1Token ← LeanIn.Task.Cancel.new
    let h1 : LeanIn.Task.Task Nat := ⟨h1Cell, h1Token⟩
    let h2Cell ← LeanIn.Task.Join.new (α := Nat)
    let h2Token ← LeanIn.Task.Cancel.new
    let h2 : LeanIn.Task.Task Nat := ⟨h2Cell, h2Token⟩
    let registered1 ← ServiceAffinity.Event.new
    let registered2 ← ServiceAffinity.Event.new
    let delivered1 ← ServiceAffinity.Event.new
    let delivered2 ← ServiceAffinity.Event.new
    let release ← ServiceAffinity.Event.new
    let firstRuns ← IO.mkRef (0 : Nat)
    let secondRuns ← IO.mkRef (0 : Nat)
    let firstValue ← IO.mkRef (none : Option Nat)
    let secondValue ← IO.mkRef (none : Option Nat)
    let liveQ ← Std.Mutex.new ([] : List LeanIn.Task.Item)
    let livePush : LeanIn.Task.Item → BaseIO Unit := fun it =>
      liveQ.atomically do set ((← get) ++ [it])
    let mkOp (h : LeanIn.Task.Task Nat) (registered delivered : ServiceAffinity.Event) :
        LeanIn.Task.Async Nat :=
      ⟨fun k ctx => do
        ServiceAffinity.Event.signal registered
        let wrapped : Nat → LeanIn.Task.Ctx → IO Unit := fun v ctx' => do
          k v ctx'
          ServiceAffinity.Event.signal delivered
        (LeanIn.Task.Async.await h).step wrapped ctx⟩
    let svc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal fun cap push _acc done => do
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap (mkOp h1 registered1 delivered1))
          (fun (v : Nat) => do
            firstValue.set (some v)
            firstRuns.modify (· + 1))
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap (mkOp h2 registered2 delivered2))
          (fun (v : Nat) => do
            secondValue.set (some v)
            secondRuns.modify (· + 1))
        ServiceAffinity.Event.wait release
        done.done 7)
      (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
      (fun _ => pure ())
      (LeanIn.Runtime.sharedPush e) 4
    let cancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap cancel)
    ServiceAffinity.Event.wait registered1
    ServiceAffinity.Event.wait registered2
    LeanIn.Task.Join.resolve h1Cell livePush 11
    LeanIn.Task.Join.resolve h2Cell livePush 22
    let _ ← ServiceAffinity.fireQueuedSteps liveQ
    ServiceAffinity.Event.wait delivered1
    ServiceAffinity.Event.wait delivered2
    ServiceAffinity.Event.signal release
    let drained ← ServiceAffinity.Event.new
    let drainCancel ← LeanIn.Task.Cancel.new
    let drainCtx := LeanIn.Task.Ctx.unbound drainCancel (LeanIn.Runtime.sharedPush e)
    (LeanIn.Async.Service.LocalService.drain svc).step
      (fun _ _ => ServiceAffinity.Event.signal drained) drainCtx
    ServiceAffinity.Event.wait drained
    let r1 ← firstRuns.get
    let r2 ← secondRuns.get
    let v1 ← firstValue.get
    let v2 ← secondValue.get
    let firstText := match v1 with | some v => toString v | none => ""
    let secondText := match v2 with | some v => toString v | none => ""
    let outst ← LeanIn.Async.Service.LocalService.outstanding svc
    carriers.stop
    carriers.join
    IO.println s!"sd|scenario=SD35|firstValue={firstText}|secondValue={secondText}|firstRuns={r1}|secondRuns={r2}|outstanding={outst}|done=1"
  finally
    carriers.stop
    carriers.join

/-- **SD36 - a blocked A reporter and an independent B pre-callback escape on one entry.** A's sentinel comes
from the second deferred `Local.onOwner` continuation; the shell reports it through `onFault`, where the fixture
records A and blocks on A's gate. While that reporter is active the driver steps B's independent `Local.onOwner`
with a prefix-shaped error before its callback. The onFault fields are attribution only: the entry's settlement
is witnessed separately by the public `LocalService.drain` completion (`drainDone`) and
`LocalService.outstanding`, with no per-sentinel terminal label. -/
private def blockedReporterRecord : IO Unit := do
  let aSentinel := "SD36_A_SENTINEL"
  let bSentinel := "LeanIn.Service.escape:" ++ "SD36_B_SENTINEL"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  try
    ServiceAffinity.awaitCarriers e 1
    let capRef ← IO.mkRef (none : Option LeanIn.Async.Service.Local)
    let aReports ← IO.mkRef (0 : Nat)
    let aContinued ← IO.mkRef (0 : Nat)
    let bReports ← IO.mkRef (0 : Nat)
    let bLabel ← IO.mkRef (none : Option String)
    let setupFailure ← IO.mkRef (none : Option String)
    let drainDone ← IO.mkRef (0 : Nat)
    let aActive ← ServiceAffinity.Event.new
    let gateA ← ServiceAffinity.Event.new
    let onFault : LeanIn.Async.Service.Fault Unit → IO Unit := fun f => do
      match f with
      | .handler err =>
          let s := toString err
          if s == aSentinel then
            aReports.modify (· + 1)
            ServiceAffinity.Event.signal aActive
            ServiceAffinity.Event.wait gateA
          else
            bReports.modify (· + 1)
            let exact := match err with
              | .userError m => m == bSentinel
              | _ => false
            bLabel.set (some (if exact then "SD36_B_SENTINEL" else "other"))
      | .publish _ => pure ()
    let svc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal (Res := Nat) fun cap push _acc _done => do
        capRef.set (some cap)
        -- D75 shape: two normal onOwner callbacks. The first onOwner's deferred continuation awaits the
        -- second; the second's deferred continuation throws A, which the shell's resumed-step catch reports
        -- and returns from. aContinued is set in the enclosing resumed continuation after the inner await
        -- returns; no op.step performs a callback-then-throw.
        let opStart : LeanIn.Task.Async Unit := ⟨fun k ctx => k () ctx⟩
        LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap opStart)
          (fun (_ : Unit) => do
            let opInner : LeanIn.Task.Async Unit := ⟨fun k ctx => k () ctx⟩
            LeanIn.Async.awaitOp push (LeanIn.Async.Service.Local.onOwner cap opInner)
              (fun (_ : Unit) => throw (IO.userError aSentinel))
            aContinued.set 1))
      (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
      onFault (LeanIn.Runtime.sharedPush e) 4
    let cancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
      (typedInjectCtx e (LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)) cancel)
    let _ ← IO.asTask (try carriers.join catch _ => ServiceAffinity.Event.signal aActive)
    ServiceAffinity.Event.wait aActive
    let cap? ← capRef.get
    match cap? with
    | none => setupFailure.set (some "the entry did not expose its Local capability")
    | some capB =>
        let opB : LeanIn.Task.Async Unit := ⟨fun _ _ => throw (IO.userError bSentinel)⟩
        let bCancel ← LeanIn.Task.Cancel.new
        let bCtx := LeanIn.Task.Ctx.unbound bCancel (LeanIn.Runtime.sharedPush e)
        -- The step's own escape is not a record field: the settlement this scenario asserts is the public
        -- drain completion below, and the catch exists only so stop/drain cleanup still runs. B's reported
        -- value is judged only by onFault's equality.
        try
          (LeanIn.Async.Service.Local.onOwner capB opB).step (fun _ _ => pure ()) bCtx
        catch _ => pure ()
    ServiceAffinity.Event.signal gateA
    -- Approved order: close admission first; let the stop's drains settle, surfacing any main-path join
    -- failure; then await the public drain.
    carriers.stop
    let joinErr ← IO.mkRef (none : Option String)
    try carriers.join catch err => joinErr.set (some (toString err))
    let drained ← ServiceAffinity.Event.new
    let drainCancel ← LeanIn.Task.Cancel.new
    let drainCtx := LeanIn.Task.Ctx.unbound drainCancel (LeanIn.Runtime.sharedPush e)
    (LeanIn.Async.Service.LocalService.drain svc).step
      (fun _ _ => do
        drainDone.set 1
        ServiceAffinity.Event.signal drained) drainCtx
    ServiceAffinity.Event.wait drained
    let ar ← aReports.get
    let ac ← aContinued.get
    let br ← bReports.get
    let dd ← drainDone.get
    let aText := if ar > 0 then aSentinel else ""
    let bText := match <- bLabel.get with | some v => v | none => ""
    let outst ← LeanIn.Async.Service.LocalService.outstanding svc
    IO.println s!"sd|scenario=SD36|aReport={aText}|aReports={ar}|bReport={bText}|bReports={br}|drainDone={dd}|outstanding={outst}|aContinued={ac}|done=1"
    match <- setupFailure.get with
    | some e => throw (IO.userError ("SD36: setup failure after cleanup: " ++ e))
    | none => pure ()
    match <- joinErr.get with
    | some e => throw (IO.userError ("SD36: main-path carriers.join failed after cleanup: " ++ e))
    | none => pure ()
  finally
    carriers.stop
    try carriers.join catch _ => pure ()

/-- **SD37 - a reporter-thrown sentinel crossing a nested foreign boundary.** B's public `Local.onOwner` commits
its callback and returns; its deferred resumed continuation starts nested A. A's `op.step` commits its callback
and then throws `SD37_A_OP_SENTINEL` before the step returns, so A's resumed continuation stays pure and the
report comes from that throwing step; A's `onFault` then records the report once and throws the distinct
`SD37_A_REPORTER_SENTINEL`, so the error carries a live A-origin tag while B's resumed item is executing. B
classifies the tag foreign and propagates it unchanged; the public outer join unwraps the exact
reporter sentinel, and the fatal reporter leaves the entry outstanding. A calibrated positive control first
drives a B-owned trigger through the same shared live `onFault`, which writes `bUnexpected` from that trigger and
increments `bReportsControl` before throwing `SD37_B_CONTROL_SENTINEL`; the public outer join captures the
sentinel, and `bUnexpectedControl` names it only when both that caught sentinel and the shared `bUnexpected` ref
holding the exact trigger agree. The control then resets `bUnexpected` and `bReports` before the live phase. The
record carries `aReports`, `bReports`, `bUnexpected`,
`bUnexpectedControl`, `bReportsControl`, `bBoundary`, the exact `outerError` and `outstanding`. A successful
outer join is recorded as `outerError=none`, so the expected sentinel can only come from the join itself.
Distinct from SD36's unregistered prefix-shaped case. -/
private def foreignReporterRecord : IO Unit := do
  let aOp := "SD37_A_OP_SENTINEL"
  let rep := "SD37_A_REPORTER_SENTINEL"
  let controlTrigger := "SD37_B_CONTROL_TRIGGER"
  let controlSentinel := "SD37_B_CONTROL_SENTINEL"
  let aReports ← IO.mkRef (0 : Nat)
  let bReports ← IO.mkRef (0 : Nat)
  let bUnexpected ← IO.mkRef (none : Option String)
  let bUnexpectedControl ← IO.mkRef (none : Option String)
  let bReportsControl ← IO.mkRef (0 : Nat)
  let bBoundary ← IO.mkRef (none : Option String)
  -- The one live reporter shared by the control and target services. Every B-owned handler error writes the
  -- shared unexpected marker from that error, so the control trigger is observable in the same ref the target
  -- leaves untouched.
  let onFault : LeanIn.Async.Service.Fault Unit -> IO Unit := fun f => do
    match f with
    | .handler err =>
        let s := toString err
        if s == controlTrigger then
          bReportsControl.modify (· + 1)
          bUnexpected.set (some s)
          throw (IO.userError controlSentinel)
        else if s == aOp then
          aReports.modify (· + 1)
          throw (IO.userError rep)
        else
          bReports.modify (· + 1)
          bUnexpected.set (some s)
    | .publish _ => pure ()
  -- Control service: distinct executor/carrier, shared reporter, captured at the public outer join.
  let ce ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let ccarriers ← LeanIn.Runtime.startCarriers ce 1
  let controlJoin ← IO.mkRef (none : Option String)
  let runControl : IO Unit := do
    ServiceAffinity.awaitCarriers ce 1
    let ccap := LeanIn.Sched.Executor.ownerStop ce (LeanIn.Sched.Executor.workerId ce 0)
    let cSvc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal (Res := Nat) fun cap _push _acc _done => do
        let ctlOp : LeanIn.Task.Async Unit := ⟨fun k ctx => do
          k () ctx
          throw (IO.userError controlTrigger)⟩
        LeanIn.Async.awaitOp _push (LeanIn.Async.Service.Local.onOwner cap ctlOp)
          (fun (_ : Unit) => pure ()))
      (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
      onFault (LeanIn.Runtime.sharedPush ce) 4
    let cCancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept cSvc ()).step (fun _ _ => pure ())
      (typedInjectCtx ce ccap cCancel)
    try ccarriers.join catch err => controlJoin.set (some (toString err))
  try
    runControl
  finally
    ccarriers.stop
    try ccarriers.join catch _ => pure ()
  -- The control witness is relational: the shared reporter must hold the exact B-owned trigger input, and the
  -- public outer join must have surfaced the reporter's own sentinel. Only that pair emits the sentinel; any
  -- other pair emits `other`. Both refs are read before the live phase resets them.
  let controlMark ← bUnexpected.get
  let controlCaught ← controlJoin.get
  let controlOK := controlCaught == some controlSentinel && controlMark == some controlTrigger
  bUnexpectedControl.set (some (if controlOK then controlSentinel else "other"))
  bReports.set 0
  bUnexpected.set none
  -- Target service: nested B->A live arm; bBoundary observed in the nested B resumed continuation.
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← LeanIn.Runtime.startCarriers e 1
  let runTarget : IO Unit := do
    ServiceAffinity.awaitCarriers e 1
    let cap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
    let svc ← LeanIn.Async.Service.newLocal
      (LeanIn.Async.Service.Handler.machineLocal (Res := Nat) fun cap _push _acc _done => do
        let opB : LeanIn.Task.Async Unit := ⟨fun k ctx => k () ctx⟩
        LeanIn.Async.awaitOp _push (LeanIn.Async.Service.Local.onOwner cap opB)
          (fun (_ : Unit) => do
            let opA : LeanIn.Task.Async Unit := ⟨fun k ctx => do
              k () ctx
              throw (IO.userError aOp)⟩
            try
              LeanIn.Async.awaitOp _push (LeanIn.Async.Service.Local.onOwner cap opA)
                (fun (_ : Unit) => pure ())
            catch err =>
              let ar <- aReports.get
              bBoundary.set (some (if ar == 1 && toString err != rep then "foreign" else "not-foreign"))
              throw err))
      (fun _ => (pure () : LeanIn.Task.EAsync Unit Unit))
      onFault (LeanIn.Runtime.sharedPush e) 4
    let cancel ← LeanIn.Task.Cancel.new
    (LeanIn.Async.Service.LocalService.accept svc ()).step (fun _ _ => pure ())
      (typedInjectCtx e cap cancel)
    let outer? ← IO.mkRef (none : Option IO.Error)
    try carriers.join catch err => outer?.set (some err)
    -- A successful join is recorded as an explicit missing marker; the expected reporter sentinel is
    -- never fabricated here, so only a join that actually returns it can satisfy the exact comparison.
    let oe := match <- outer?.get with
      | some err => toString err
      | none => "none"
    let rc ← aReports.get
    let br ← bReports.get
    let bu ← bUnexpected.get
    let bc ← bUnexpectedControl.get
    let brc ← bReportsControl.get
    let bd ← bBoundary.get
    let buText := match bu with | some v => v | none => "none"
    let bcText := match bc with | some v => v | none => "none"
    let bdText := match bd with | some v => v | none => "none"
    let outst ← LeanIn.Async.Service.LocalService.outstanding svc
    IO.println s!"sd|scenario=SD37|aReports={rc}|bReports={br}|bUnexpected={buText}|bUnexpectedControl={bcText}|bReportsControl={brc}|bBoundary={bdText}|outerError={oe}|outstanding={outst}|done=1"
  try
    runTarget
  finally
    carriers.stop
    try carriers.join catch _ => pure ()

/-- The close-refusal error the public stall read raises when its cleanup close is refused. -/
private def recvStallErrorTag (err : IO.Error) : String :=
  match err with
  | .userError message =>
      if message.startsWith "Io: the shim refused the cleanup close of connection " &&
          message.endsWith " after a refused read submission" then
        "cleanup-close-refused"
      else
        "other"
  | _ => "other"

/-- A full submission queue makes the public stall read's cleanup close fail. A committed owner-lane item
calibrates the public snapshot before the read; the same lane shows whether the refused read left another item
when the executor stops. -/
private def recvStallCancelRecord : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let submissionRefused ← IO.mkRef (0 : Nat)
  let recvError ← IO.mkRef "not-run"
  let calibrationHook ← IO.mkRef (0 : Nat)
  let setupFailure ← IO.mkRef (none : Option String)
  let ownerLaneItems ← IO.mkRef 0
  Runtime.withCarrierLoop fun lp => do
    let listener ← Runtime.Listener.bind (Runtime.loopback 0) 511
    let bound ← Runtime.Listener.sockName listener
    let port ← match bound with
      | .v4 address => pure address.port
      | .v6 _ => throw (IO.userError "SD39: the loopback listener did not bind IPv4")
    let calibrationRan ← IO.mkRef false
    let connection ← IO.mkRef (none : Option LeanIn.Runtime.Conn)
    let connectProgram : LeanIn.Task.Async Unit := ⟨fun finish ctx => do
      (Runtime.Io.connect (Runtime.loopback port) 5000).step (fun connected ctx' => do
        match connected with
        | .error err =>
            setupFailure.set (some ("loopback connect failed: " ++ toString err))
            finish () ctx'
        | .ok conn =>
            connection.set (some conn)
            finish () ctx') ctx⟩
    let driverError ←
      try
        Runtime.runOn lp e connectProgram
        match ← connection.get with
        | none => pure ()
        | some conn =>
            let operationProgram : LeanIn.Task.Async Unit := ⟨fun finish ctx => do
              let owner := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 0)
              let calibration := LeanIn.Task.Item.ofAction (calibrationRan.set true)
              match ← LeanIn.Sched.Executor.OwnerStop.register owner calibration with
              | none =>
                  setupFailure.set (some "the lane-0 calibration registration was refused")
                  finish () ctx
              | some id =>
                  match ← LeanIn.Sched.Executor.OwnerStop.commitOwner owner id calibration with
                  | .refused =>
                      setupFailure.set (some "the lane-0 calibration commit was refused")
                      finish () ctx
                  | .accepted =>
                      let before ← e.snapshot
                      let laneDepth := match before.pinned with
                        | depth :: _ => depth
                        | [] => 0
                      let alreadyRan ← calibrationRan.get
                      let calibrated := laneDepth == 1 && !alreadyRan
                      calibrationHook.set (if calibrated then 1 else 0)
                      let callerOwnsLoop ← Runtime.Io.ownsCarrierLoop
                      if !calibrated then
                        setupFailure.set (some "the public snapshot did not contain the known lane-0 item")
                        finish () ctx
                      else if !callerOwnsLoop then
                        setupFailure.set (some "the operation step did not run on the caller-owned loop thread")
                        finish () ctx
                      else
                        let mut refused := false
                        for _ in [:9000] do
                          if !refused then
                            refused := (← LeanIn.Runtime.npUvConnect
                              (0x7F000001 : UInt32) port.toUInt32 (0xFFFFFFF0 : UInt32) 0) == 0
                        submissionRefused.set (if refused then 1 else 0)
                        if refused then
                          try
                            (Runtime.Io.recvStall conn 60000 64).step (fun result ctx' => do
                              let tag := match result with
                                | .error err => recvStallErrorTag err
                                | .ok _ => "ok"
                              recvError.set tag
                              finish () ctx') ctx
                          catch err =>
                            recvError.set (recvStallErrorTag err)
                            finish () ctx
                        else
                          setupFailure.set (some "the loopback submission queue did not refuse within 9000 attempts")
                          finish () ctx⟩
            Runtime.runOn lp e operationProgram
        pure none
      catch err =>
        pure (some (toString err))
    e.stop
    let after ← e.snapshot
    let laneDepth := match after.pinned with
      | depth :: _ => depth
      | [] => 0
    ownerLaneItems.set laneDepth
    match ← setupFailure.get with
    | some message => throw (IO.userError ("SD39 setup: " ++ message))
    | none =>
        match driverError with
        | some message => throw (IO.userError ("SD39 driver: " ++ message))
        | none => pure ()
  let submitted ← submissionRefused.get
  let readResult ← recvError.get
  let calibrated ← calibrationHook.get
  let laneItems ← ownerLaneItems.get
  IO.println s!"sd|scenario=SD39|submissionRefused={submitted}|recvError={readResult}|calibrationHook={calibrated}|ownerLaneItems={laneItems}|done=1"
/-- **SD40 — a context for another lane does not prove that this thread owns it.** A channel receiver parks
on worker 1. The caller drives worker 0 and sends through the public channel API using a same-executor context
that names worker 1; the public snapshot's broadcast count records the settlement route. -/
private def forgedOwnerSettlementRecord : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let channel ← LeanIn.Task.Sync.Channel.new Nat 1
  let ownerCap := LeanIn.Sched.Executor.ownerStop e (LeanIn.Sched.Executor.workerId e 1)
  let control ← IO.mkRef (none : Option String)
  let forgedMatch ← IO.mkRef (none : Option String)
  let beforeWake ← IO.mkRef (none : Option Nat)
  let afterWake ← IO.mkRef (none : Option Nat)
  let wakeDelta ← IO.mkRef (none : Option Nat)
  let route ← IO.mkRef (none : Option String)
  let stopMatchText : Option Bool → String
    | some true => "some:true"
    | some false => "some:false"
    | none => "none"
  let carriers ← LeanIn.Runtime.startCarriersFrom e 1 1
  try
    let receiver : LeanIn.Task.Async Unit := ⟨fun k ctx => do
      match ctx.currentOwnerLane? with
      | some (_, 1) => pure ()
      | _ => throw (IO.userError "SD40 setup: the channel receiver did not run on worker 1")
      let controlMatch ← ownerStopMatchIO (ctx.matchesCurrentOwnerStop ownerCap)
      let controlValue := stopMatchText controlMatch
      (LeanIn.Task.Sync.Channel.recv channel).step (fun _ ctx' => k () ctx') ctx
      control.set (some controlValue)⟩
    let _ ← LeanIn.Runtime.Handle.spawn (LeanIn.Runtime.handle e) LeanIn.Runtime.Priority.normal receiver
    let driver : LeanIn.Task.Async Unit := ⟨fun finish callerCtx => do
      match callerCtx.currentOwnerLane? with
      | some (_, 0) => pure ()
      | _ => throw (IO.userError "SD40 setup: the public runFresh root did not run on worker 0")
      let forgedCancel ← LeanIn.Task.Cancel.new
      let forgedCtx := LeanIn.Task.Ctx.at forgedCancel
        (fun _ it => LeanIn.Runtime.sharedPush e it)
        (LeanIn.Runtime.sharedPush e)
        (fun n it => LeanIn.Sched.Executor.tryPushPinnedRaw e n it)
        (LeanIn.Sched.Executor.ownerToken e) {} 1 none (some ownerCap)
        (LeanIn.Runtime.ownerIdentities e)
      let forgedMatchValue ← ownerStopMatchIO (forgedCtx.matchesCurrentOwnerStop ownerCap)
      forgedMatch.set (some (stopMatchText forgedMatchValue))
      let mut ownerParked := false
      for _ in [:4096] do
        unless ownerParked do
          let snapshot ← e.snapshot
          let receiverRegistered ← control.get
          ownerParked := snapshot.parked > 0 && receiverRegistered.isSome
      unless ownerParked do
        throw (IO.userError "SD40 setup: the bounded public snapshot reads did not observe the registered parked receiver")
      let before ← e.snapshot
      beforeWake.set (some before.pinnedBroadcasts)
      (LeanIn.Task.Sync.Channel.send channel 41).step (fun result _ => do
        match result with
        | .sent =>
            let after ← e.snapshot
            afterWake.set (some after.pinnedBroadcasts)
            if after.pinnedBroadcasts < before.pinnedBroadcasts then
              throw (IO.userError "SD40 setup: the public wake counter moved backwards")
            let delta := after.pinnedBroadcasts - before.pinnedBroadcasts
            wakeDelta.set (some delta)
            route.set (some (if delta == 1 then "commitStop" else if delta == 0 then "commitStopOwner" else "other"))
            finish () callerCtx
        | .closed =>
            throw (IO.userError "SD40 setup: the public channel refused the single send")
        | .full =>
            throw (IO.userError "SD40 setup: the public channel reported full despite one free slot")) forgedCtx⟩
    LeanIn.Runtime.runFresh e driver
  finally
    carriers.stop
    carriers.join
  let some forgedMatchText := ← forgedMatch.get |
    throw (IO.userError "SD40 setup: the caller context was not sampled")
  let some controlText := ← control.get |
    throw (IO.userError "SD40 setup: the receiver context was not sampled")
  let some before := ← beforeWake.get |
    throw (IO.userError "SD40 setup: the before-wake snapshot was not sampled")
  let some after := ← afterWake.get |
    throw (IO.userError "SD40 setup: the after-wake snapshot was not sampled")
  let some delta := ← wakeDelta.get |
    throw (IO.userError "SD40 setup: the wake delta was not sampled")
  let some routeText := ← route.get |
    throw (IO.userError "SD40 setup: the wake-counter route was not classified")
  IO.println s!"sd|scenario=SD40|forgedMatch={forgedMatchText}|control={controlText}|route={routeText}|beforeWake={before}|afterWake={after}|wakeDelta={delta}|done=1"

/-- The `--stop-drain-contract` entry: run `SD28`, `SD29`, `SD30`, `SD31`, `SD32`, `SD35`, `SD36`, `SD37`, `SD39` or `SD40`. -/
def stopDrainContract (scenario : String) : IO UInt32 := do
  match scenario with
  | "SD28" => localOwnerStop; return 0
  | "SD29" => localOwnerThrowCommitWins; localOwnerThrowStopWins; return 0
  | "SD30" => localCallbackThrow; return 0
  | "SD31" => forgedWorkerRecord; return 0
  | "SD32" => reporterThrowRecord; return 0
  | "SD35" => twoOwnerPendingRecord; return 0
  | "SD36" => blockedReporterRecord; return 0
  | "SD37" => foreignReporterRecord; return 0
  | "SD39" => recvStallCancelRecord; return 0
  | "SD40" => forgedOwnerSettlementRecord; return 0
  | _ =>
    IO.eprintln "controls --stop-drain-contract takes SD28, SD29, SD30, SD31, SD32, SD35, SD36, SD37, SD39 or SD40"
    return 2

end StopDrain

/-! **Test-only native owner-safety harness.** The five `--native-owner-safety` selectors exercise only
public `CarrierLoop`/`npUvRunNowait`/native-free entry points; the local peer and the connect/drive
helper are provided by the contract's link-time fixture (`tests/native-registration-driver.c`). They
print one parsed record and leave the verdict to the contract script. -/

private def ownerAffinityPrefix : String :=
  "Io.CarrierLoop: a loop is driven only by its owning carrier thread"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError m => m
  | _ => e.toString

private def nr5Lease : IO UInt32 := do
  -- The first dedicated task completes and releases its lease before the second is spawned.
  let first ← IO.asTask (do
    let tid ← IO.getTID
    let r ← Runtime.Io.npUvRunNowait
    return (tid, r)) _root_.Task.Priority.dedicated
  match ← IO.wait first with
  | .error _ => return 2
  | .ok (tid1, r1) =>
      let second ← IO.asTask (do
        let tid ← IO.getTID
        let r ← Runtime.Io.npUvRunNowait
        return (tid, r)) _root_.Task.Priority.dedicated
      match ← IO.wait second with
      | .error _ => return 2
      | .ok (tid2, r2) =>
          IO.println s!"nr5lease|tid1={tid1}|tid2={tid2}|ctx1=0|ctx2=0|result1={r1}|result2={r2}"
          return 0

private def nr11InlinePush : LeanIn.Task.Item → BaseIO Unit :=
  fun it => EIO.catchExceptions it.fire (fun _ => pure ())

private partial def nr11DriveConnect (fuel : Nat)
    (done : IO.Ref (Option (Except IO.Error Runtime.Conn))) :
    IO (Option (Except IO.Error Runtime.Conn)) := do
  match ← done.get with
  | some r => return some r
  | none =>
    if fuel == 0 then return none
    else
      let _ ← Runtime.Io.driveOnce false
      nr11DriveConnect (fuel - 1) done

private partial def nr11DriveAccept (fuel : Nat) (lsn : Runtime.Listener) :
    IO (Option Runtime.Conn) := do
  match ← Runtime.Listener.tryAccept lsn with
  | some c => return some c
  | none =>
    if fuel == 0 then return none
    else
      let _ ← Runtime.Io.driveOnce false
      nr11DriveAccept (fuel - 1) lsn

private partial def nr11DriveRead (fuel : Nat)
    (got : IO.Ref (Option (Except IO.Error (Option ByteArray)))) : IO Unit := do
  match ← got.get with
  | some _ => pure ()
  | none =>
    if fuel == 0 then pure ()
    else
      let _ ← Runtime.Io.driveOnce false
      nr11DriveRead (fuel - 1) got

private def nr11 : IO UInt32 := do
  let l ← Runtime.Io.CarrierLoop.new
  l.bootstrap
  Runtime.Io.registerCarrierLoop l
  let lsn ← Runtime.Listener.bind (Runtime.loopback 0)
  let addr ← Runtime.Listener.sockName lsn
  let port : UInt16 := match addr with
    | .v4 a => a.port
    | _ => 0
  if port == 0 then
    IO.println "nr11|setup|peer"
    return 2
  -- A real public connect through the carrier loop's own context.
  let done ← IO.mkRef (none : Option (Except IO.Error Runtime.Conn))
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel nr11InlinePush
  (Runtime.Io.connect (Runtime.loopback port) 5000).step (fun r _ => done.set (some r)) ctx
  let client ← match ← nr11DriveConnect 128 done with
    | some (.ok c) => pure c
    | _ =>
        IO.println "nr11|setup|connect"
        l.shutdownAndFree
        throw (IO.userError "nr11: no public connect completed")
  let peer ← match ← nr11DriveAccept 128 lsn with
    | some c => pure c
    | none =>
        IO.println "nr11|setup|accept"
        l.shutdownAndFree
        throw (IO.userError "nr11: no accepted peer connection")
  -- A real public pending recvRaw on the carrier loop's own connection.
  let got ← IO.mkRef (none : Option (Except IO.Error (Option ByteArray)))
  Runtime.Io.recvRaw client 64 (fun r => got.set (some r))
  -- The owner identity is read on the owner thread itself; no private runtime field is inspected.
  let ownerTid ← IO.getTID
  -- The sole When: an off-owner task calls the public shutdownAndFree. The worker confirms it is not
  -- the owner thread before the call; the same thread would make the scenario setup invalid.
  let res ← IO.asTask (do
    let tid ← IO.getTID
    if tid == ownerTid then
      return (tid, false, (none : Option String))
    let outcome ← try
      l.shutdownAndFree
      pure (none : Option String)
    catch e => pure (some (errorText e))
    return (tid, true, outcome)) _root_.Task.Priority.dedicated
  match ← IO.wait res with
  | .error e => throw e
  | .ok (tid, proceeded, outcome) =>
    if !proceeded then
      IO.println s!"nr11|setup|worker-tid-equals-owner|tid-off={tid}|tid-owner={ownerTid}"
      return 2
    let message := outcome.getD "none"
    let isRefusal := outcome.isSome && message.startsWith ownerAffinityPrefix
    let prefixText := if isRefusal then ownerAffinityPrefix else message
    if !isRefusal then
      -- Base behavior or any other error: stop without touching the loop or connection again.
      IO.println s!"nr11|refused=0|prefix={prefixText}|message={message}|tid-off={tid}|tid-owner={ownerTid}|read-ok=0|payload="
      return 0
    -- Only on the exact refusal: release the held peer payload and complete the owner's read.
    let payload := "PAYLOAD".toUTF8
    (try Runtime.Io.sendRaw peer payload (fun _ => pure ()) catch _ => pure ())
    nr11DriveRead 128 got
    let ok := match ← got.get with
      | some (.ok (some b)) => b == payload
      | _ => false
    IO.println s!"nr11|refused=1|prefix={prefixText}|message={message}|tid-off={tid}|tid-owner={ownerTid}|read-ok={if ok then 1 else 0}|payload=PAYLOAD"
    l.shutdownAndFree
    return 0

private def nr18 : IO UInt32 := do
  let l ← Runtime.Io.CarrierLoop.newUnbound
  let h := l.nativeHandle
  let res ← IO.asTask (do
    let r ← LeanIn.Runtime.npUvCtxFree h
    return r) _root_.Task.Priority.dedicated
  let waited ← IO.wait res
  let free := match waited with
    | .ok v => v
    | .error _ => 2
  let bindError ← try
      l.bindOwner
      pure (0 : UInt32)
    catch _ => pure 1
  IO.println s!"nr18|free={free}|bind-error={bindError}|handle={h}"
  return 0

private def nr19 : IO UInt32 := do
  let l ← Runtime.Io.CarrierLoop.newUnbound
  l.bindOwner
  let owner := (← IO.getTID).toNat
  let res ← IO.asTask (do
    let tid := (← IO.getTID).toNat
    if tid == owner then
      return (tid, 2, (none : Option UInt32))
    let r ← LeanIn.Runtime.npUvCtxFree l.nativeHandle
    return (tid, 1, some r)) _root_.Task.Priority.dedicated
  match ← IO.wait res with
  | .error e => throw e
  | .ok (tid, status, rOpt) =>
    if status == 2 then
      IO.println s!"nr19|setup|worker-tid-equals-owner|tid-owner={owner}|tid-free={tid}"
      return 2
    let r := rOpt.getD 2
    if r != 0 then
      -- Base behavior (or any other non-refusal): stop without touching the handle again.
      IO.println s!"nr19|tid-owner={owner}|tid-free={tid}|phase=pre-drive|free={r}"
      return 0
    let run ← LeanIn.Runtime.npUvCtxRunNowait l.nativeHandle
    let ownerFree ← try
        l.shutdownAndFree
        pure (1 : UInt32)
      catch _ => pure (0 : UInt32)
    IO.println s!"nr19|tid-owner={owner}|tid-free={tid}|phase=pre-drive|free={r}|owner-run={run}|owner-free={ownerFree}"
    return 0

private def nr20 : IO UInt32 := do
  let l ← Runtime.Io.CarrierLoop.newUnbound
  l.bindOwner
  let _ ← LeanIn.Runtime.npUvCtxRunNowait l.nativeHandle
  let owner := (← IO.getTID).toNat
  let res ← IO.asTask (do
    let tid := (← IO.getTID).toNat
    if tid == owner then
      return (tid, (2 : UInt32), "setup")
    let outcome ←
      try
        let r ← LeanIn.Runtime.npUvCtxRunNowait l.nativeHandle
        pure ((0 : UInt32), s!"ok:{r}")
      catch e => pure ((1 : UInt32), s!"error:{errorText e}")
    return (tid, outcome.1, outcome.2)) _root_.Task.Priority.dedicated
  match ← IO.wait res with
  | .error e => throw e
  | .ok (tid, err, text) =>
    if err == 2 then
      IO.println s!"nr20|setup|worker-tid-equals-owner|tid-owner={owner}|tid-off={tid}"
      return 2
    if err == 0 then
      -- Base behavior: the off-owner call returned success; stop without touching the handle.
      IO.println s!"nr20|tid-owner={owner}|tid-off={tid}|owner-error=0|message={text}"
      return 0
    let run ← LeanIn.Runtime.npUvCtxRunNowait l.nativeHandle
    let ownerFree ← try
        l.shutdownAndFree
        pure (1 : UInt32)
      catch _ => pure (0 : UInt32)
    IO.println s!"nr20|tid-owner={owner}|tid-off={tid}|owner-error=1|message={text}|owner-run={run}|owner-free={ownerFree}"
    return 0

/-- The test-only native owner-safety selectors. -/
def nativeOwnerSafety (args : List String) : IO UInt32 := do
  match args with
  | ["NR5-lease"] => nr5Lease
  | ["NR11"] => nr11
  | ["NR18"] => nr18
  | ["NR19"] => nr19
  | ["NR20"] => nr20
  | _ =>
    IO.eprintln "controls --native-owner-safety takes NR5-lease, NR11, NR18, NR19 or NR20"
    return 2

/-! ## Cancellation-finalizer records

These modes drive the public pinned route (`Runtime.serveGroupCarriers`) and its public task operations
(`Pinned.spawn`, `Pinned.finally`, `Pinned.cancel`, `Pinned.await`). They record what a cancellation did
to the child's registered finalizer and cell. `PinnedTask.awaitCleanup` exposes the separate terminal cleanup
result; it does not replace the child outcome returned by `Pinned.await`. They add no test-only seam: the
finalizer is the caller's own hook, and every observation is a record the caller's step writes.

For these pinned-route controls, `Pinned.finally` is the caller-facing registration operation; plain `Async.finally` is the general task-finalizer API. A finalizer that parks
does so through `PinnedConn.awaitLeaf`, the same public seam an application uses for arbitrary owner-side
I/O. The gate in the CF2 record is released by a dedicated thread, so no carrier blocks and no clock is
read; the `cfFakeClock` body never fires, so the child can only be settled by the cancellation. -/

/-- A clock whose timers never fire: a pinned body that sleeps on it parks until its token is set. -/
private def cfFakeClock : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

/-- Run one IO action on the connection's owner through the public pinned leaf seam. -/
private def cfOwnerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- The classification a record uses for an outcome, whatever payload a success carries. -/
private def cfKind {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error (.userError _) => "userError"
  | .error _ => "otherError"

/-- Render an error-valued field. A success is `-` because the field names an error; a `.userError`
carries its constructor tag and complete payload; any other constructor has no lossless exact payload
and is the same `-` omission marker. -/
private def cfErrorText {α : Type} : Except IO.Error α → String
  | .ok _ => "-"
  | .error (.userError msg) => s!"userError:{msg}"
  | .error _ => "-"

/-- Signal on a one-slot control channel. The channel is never closed and the send never finds it full,
so both refusals are a broken control rather than a record value. -/
private def cfTaskSignal (c : LeanIn.Task.Sync.Channel Unit) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Sync.Channel.send c () with
  | .sent => pure ()
  | .full =>
      monadLift (throw (IO.userError "cf: a control channel was full on a parking send") : IO Unit)
  | .closed =>
      monadLift (throw (IO.userError "cf: a control channel was closed before its signal") : IO Unit)

/-- Wait for a one-slot control channel's signal. The channel is never closed and the wait always parks
on an empty channel, so a close or a non-parking empty report is a broken control. -/
private def cfTaskWait (c : LeanIn.Task.Sync.Channel Unit) : LeanIn.Task.Async Unit := do
  match ← LeanIn.Task.Sync.Channel.recv c with
  | .value () => pure ()
  | .closed =>
      monadLift (throw (IO.userError "cf: a control channel was closed before its signal") : IO Unit)
  | .empty =>
      monadLift (throw (IO.userError "cf: a control channel reported empty on a parking wait") : IO Unit)

/-- Run one `Task.Async` record script on a fresh one-carrier executor. The script's own steps print the
record; no pinned connection, no listener and no other harness state are involved. -/
private def cfRunTaskScript (prog : LeanIn.Task.Async Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let _ ← Runtime.run e prog
  return 0

/-- **CF5's record.** `Runtime.Leaf.race` returns the ready `Nat` task while the losing wrapped task's gated
finalizer has only entered. The loser is probed with the public `Task.select` against the finalizer's own
entry observer, so a handle that settled before its cleanup completed would win that select instead of the
entry; the loser's own result is read only after the gate is released. The race contributes the
`(index, value)` pair it returns; the entry observer contributes a fixed sentinel and no cleanup outcome. -/
private def cfRaceRecord : LeanIn.Task.Async Unit := do
  let startC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let enteredC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let gateC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let entered ← monadLift (IO.mkRef false)
  let finals ← monadLift (IO.mkRef (0 : Nat))
  let hooks ← monadLift Runtime.Hooks.new
  -- The ready first task: resolve it before the race so its own value, not a cancellation, is the winner.
  let winner ← LeanIn.Task.Async.spawn (pure (17 : Nat))
  let _ ← LeanIn.Task.Async.await winner
  -- The loser's body announces that its step ran and then parks; the wrapper registers the finalizer in
  -- its first step, so the announcement also establishes that registration.
  let loser ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal startC
      let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
      pure (0 : Nat))
    (do
      monadLift (entered.set true : IO Unit)
      cfTaskSignal enteredC
      cfTaskWait gateC
      monadLift (finals.modify (· + 1) : IO Unit)))
  let enteredH ← LeanIn.Task.Async.spawn (do
    cfTaskWait enteredC
    pure (9 : Nat))
  cfTaskWait startC
  let v : Nat := 29
  let (winnerIndex, winnerValue) ← Runtime.Leaf.race hooks v winner [loser]
  let (sel, _) ← LeanIn.Task.select loser [enteredH]
  let entry ← monadLift (entered.get : IO Bool)
  let entryText := if entry then "yes" else "no"
  if sel == 1 then
    cfTaskSignal gateC
    let loserValue ← LeanIn.Task.Async.await loser
    let count ← monadLift (finals.get : IO Nat)
    monadLift (IO.println
      (s!"cf|case=CF5|winnerIndex={winnerIndex}|winnerValue={winnerValue}|raceValue={v}" ++
       s!"|selectIndex={sel}|finEntry={entryText}" ++
       s!"|loserValueAfterGate={loserValue}|loserFinalizerCount={count}"))
  else
    -- The settled loser won the select, so no entry will come: nothing is released or awaited here.
    let count ← monadLift (finals.get : IO Nat)
    monadLift (IO.println
      (s!"cf|case=CF5|winnerIndex={winnerIndex}|winnerValue={winnerValue}|raceValue={v}" ++
       s!"|selectIndex={sel}|finEntry={entryText}" ++
       s!"|loserValueAfterGate=-|loserFinalizerCount={count}"))

/-- **CF-drain's record.** Public `Registry.drain` is still running while the cancelled wrapped handle's
gated finalizer has only entered. The drain is spawned so its own step signals before it takes the
registry, a same-executor heartbeat signals from its own step while the drain is pending, and the drain and
the entry observer are selected between: a drain that returned before the entry would win that select
instead. The heartbeat is the preservation control — it runs only if the drain did not block the carrier. -/
private def cfDrainRecord : LeanIn.Task.Async Unit := do
  let startC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let enteredC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let gateC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let drainStartedC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let heartbeatC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let entered ← monadLift (IO.mkRef false)
  let finals ← monadLift (IO.mkRef (0 : Nat))
  let reg ← monadLift
    (LeanIn.Task.Registry.new : IO (LeanIn.Task.Registry (Except IO.Error Unit)))
  let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal startC
      let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
      pure (Except.ok () : Except IO.Error Unit))
    (do
      monadLift (entered.set true : IO Unit)
      cfTaskSignal enteredC
      cfTaskWait gateC
      monadLift (finals.modify (· + 1) : IO Unit)))
  let enteredH ← LeanIn.Task.Async.spawn (do
    cfTaskWait enteredC
    pure ())
  cfTaskWait startC
  let push ← LeanIn.Task.Async.push
  monadLift (LeanIn.Task.Registry.add reg h)
  monadLift (LeanIn.Task.Task.cancel h push
    (Except.error (IO.userError "cf: CF-drain child cancelled")))
  let drainH ← LeanIn.Task.Async.spawn (do
    cfTaskSignal drainStartedC
    LeanIn.Task.Registry.drain reg)
  cfTaskWait drainStartedC
  let _ ← LeanIn.Task.Async.spawn (cfTaskSignal heartbeatC)
  cfTaskWait heartbeatC
  let (sel, _) ← LeanIn.Task.select drainH [enteredH]
  let entry ← monadLift (entered.get : IO Bool)
  let entryText := if entry then "yes" else "no"
  if sel == 1 then
    cfTaskSignal gateC
    let settled ← LeanIn.Task.Async.await h
    let _ ← LeanIn.Task.Async.await drainH
    let count ← monadLift (finals.get : IO Nat)
    monadLift (IO.println
      (s!"cf|case=CF-drain|selectIndex={sel}|finEntry={entryText}" ++
       s!"|finalizerCount={count}|carrierBlocked=no" ++
       s!"|outcome={cfKind settled}|outcomeError={cfErrorText settled}"))
  else
    -- The drain returned and won the select: neither handle is released or awaited, and the fields the
    -- cut cannot observe are omitted rather than synthesised. The heartbeat signalled here too, so the
    -- preservation control reports the event it measured rather than an omission.
    monadLift (IO.println
      (s!"cf|case=CF-drain|selectIndex={sel}|finEntry={entryText}" ++
       "|finalizerCount=-|carrierBlocked=no|outcome=-|outcomeError=-"))

/-- **CF7b's record.** A wrapped handle whose body has completed while its gated finalizer is running: the
fin-entry observer wins the public `Task.select` while the handle is still unsettled, the cancellation then
arrives, the handle is probed for readiness with a second `Task.select` before the gate is released, and it
is awaited once after the release. -/
private def cfCancelWhileGatedRecord : LeanIn.Task.Async Unit := do
  let startC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let enteredC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let gateC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let entered ← monadLift (IO.mkRef false)
  let finals ← monadLift (IO.mkRef (0 : Nat))
  let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal startC
      pure (Except.ok (7 : Nat)))
    (do
      monadLift (entered.set true : IO Unit)
      cfTaskSignal enteredC
      cfTaskWait gateC
      monadLift (finals.modify (· + 1) : IO Unit)))
  let enteredH ← LeanIn.Task.Async.spawn (do
    cfTaskWait enteredC
    pure (Except.ok (9 : Nat)))
  cfTaskWait startC
  let (sel, _) ← LeanIn.Task.select h [enteredH]
  let entry ← monadLift (entered.get : IO Bool)
  let entryText := if entry then "yes" else "no"
  if sel == 1 then
    let push ← LeanIn.Task.Async.push
    monadLift (LeanIn.Task.Task.cancel h push
      (Except.error (IO.userError "cf: CF7b child cancelled")))
    -- An already-resolved sentinel makes the second select a readiness probe: the handle wins only if it
    -- has settled, and the sentinel wins while the parked finalizer still holds the settlement.
    let readyH ← LeanIn.Task.Async.spawn (pure (Except.ok (0 : Nat)))
    let _ ← LeanIn.Task.Async.await readyH
    let (readySel, _) ← LeanIn.Task.select h [readyH]
    let before := if readySel == 1 then "pending" else "ready"
    cfTaskSignal gateC
    let settled ← LeanIn.Task.Async.await h
    let count ← monadLift (finals.get : IO Nat)
    monadLift (IO.println
      (s!"cf|case=CF7b|selectIndex={sel}|finEntry={entryText}|handleBeforeRelease={before}" ++
       s!"|finalizerCount={count}" ++
       s!"|outcome={cfKind settled}|outcomeError={cfErrorText settled}"))
  else
    -- The settled handle won the select, so no entry will come: no cancellation is issued and no cleanup
    -- field is observed or synthesised.
    monadLift (IO.println
      (s!"cf|case=CF7b|selectIndex={sel}" ++
       s!"|finEntry={entryText}" ++
       "|handleBeforeRelease=-|finalizerCount=-|outcome=-|outcomeError=-"))

/-- **CF11's record.** The finalizer's entry observer wins the public `Task.select` against the wrapped
handle, which settles with the body's own value only after the gate is released. The observer waits on a
sync channel, so the caller inspects no task cell and installs no registration hook. -/
private def cfEntryObserverRecord : LeanIn.Task.Async Unit := do
  let startC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let enteredC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let gateC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let finals ← monadLift (IO.mkRef (0 : Nat))
  let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal startC
      pure (7 : Nat))
    (do
      cfTaskSignal enteredC
      cfTaskWait gateC
      monadLift (finals.modify (· + 1) : IO Unit)))
  let entered ← LeanIn.Task.Async.spawn (do
    cfTaskWait enteredC
    pure (9 : Nat))
  cfTaskWait startC
  let (sel, selValue) ← LeanIn.Task.select h [entered]
  if sel == 1 then
    cfTaskSignal gateC
    let value ← LeanIn.Task.Async.await h
    let count ← monadLift (finals.get : IO Nat)
    monadLift (IO.println
      (s!"cf|case=CF11|selectIndex={sel}|selectedValue={selValue}" ++
       s!"|finalizerCount={count}|handleValue={value}"))
  else
    -- The settled handle won the select, so no entry will come and the handle is not awaited here.
    monadLift (IO.println
      (s!"cf|case=CF11|selectIndex={sel}|selectedValue={selValue}|finalizerCount=-|handleValue=-"))

/-- **CF12's record.** A cancelled wrapped handle whose finalizer is resumed through an ordinary
sync-channel wait and then throws. A spawned `enteredH` owns the finalizer's entry signal, so
`Task.select drainH [enteredH]` returns the entry observer only if the drain is still unsettled when the
finalizer has entered and parked; the caller itself reads no entry event. Then one separate observer awaits
the handle, the caller-side cleanup accessor is read only after that observer returns, and the drain is
awaited separately: the handle keeps the caller's cancellation while the cleanup channel carries the
finalizer's own failure. -/
private def cfCleanupDeliveryRecord : LeanIn.Task.Async Unit := do
  let startC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let enteredC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let gateC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let drainStartedC ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let reg ← monadLift
    (LeanIn.Task.Registry.new : IO (LeanIn.Task.Registry (Except IO.Error Unit)))
  let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal startC
      let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
      pure (Except.ok () : Except IO.Error Unit))
    (do
      cfTaskSignal enteredC
      cfTaskWait gateC
      monadLift (throw (IO.userError "cf: CF12 finalizer failed") : IO Unit)))
  cfTaskWait startC
  let push ← LeanIn.Task.Async.push
  monadLift (LeanIn.Task.Registry.add reg h)
  -- The entry observer is the signal's only reader, so its resolved cell is the select's second handle. It
  -- is spawned before the cancellation, which is what starts the finalizer that signals the channel.
  let enteredH ← LeanIn.Task.Async.spawn (do
    cfTaskWait enteredC
    pure ())
  monadLift (LeanIn.Task.Task.cancel h push
    (Except.error (IO.userError "cf: CF12 child cancelled")))
  let drainH ← LeanIn.Task.Async.spawn (do
    cfTaskSignal drainStartedC
    LeanIn.Task.Registry.drain reg)
  cfTaskWait drainStartedC
  let (sel, _) ← LeanIn.Task.select drainH [enteredH]
  if sel == 1 then
    -- The entry observer won while the drain was unsettled and the gate was still closed, so the drain's
    -- own await of `h` cannot have returned before the finalizer's cleanup.
    let observer ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.await h)
    cfTaskSignal gateC
    let settled ← LeanIn.Task.Async.await observer
    let cleanup ← LeanIn.Task.Task.awaitCleanup h
    let _ ← LeanIn.Task.Async.await drainH
    monadLift (IO.println
      (s!"cf|case=CF12|drainSelectIndex={sel}|awaitOutcome={cfKind settled}" ++
       s!"|awaitError={cfErrorText settled}|cleanupOutcome={cfKind cleanup}" ++
       s!"|cleanupError={cfErrorText cleanup}"))
  else
    -- The drain settled before the finalizer entered: nothing further is released or awaited.
    monadLift (IO.println
      (s!"cf|case=CF12|drainSelectIndex={sel}" ++
       "|awaitOutcome=-|awaitError=-|cleanupOutcome=-|cleanupError=-"))

/-- **CF7a's record.** A running handler has a gated counted finalizer, so the cancellation's batch take keeps
the token claimed and the handle unsettled while its slot is parked. A dedicated non-carrier thread runs the
cancellation, and a handler step then registers a second, gated cleanup through the public `Task.onCancel` seam;
that registration loses the batch take yet stays counted, dispatches under a fresh cleanup token on the
registering step's recorded owner route, and holds settlement until its continuation is released. -/
private def cf7aRecord : LeanIn.Task.Async Unit := do
  let bodyStarted ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let baseEntered ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let baseGate ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupEntered ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupGate ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupDone ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let probeStarted ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let baseFinals ← monadLift (IO.mkRef (0 : Nat))
  let onCancelFinals ← monadLift (IO.mkRef (0 : Nat))
  let cancellerTid ← monadLift (IO.mkRef (0 : UInt64))
  let cleanupTid ← monadLift (IO.mkRef (0 : UInt64))
  let cleanupBodySet ← monadLift (IO.mkRef false)
  let cancelErr ← monadLift (IO.mkRef (none : Option String))
  let probeOutcome ← monadLift (IO.mkRef (none : Option (Except IO.Error Unit)))
  let cancelDoneCell ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let cancelDoneTok ← monadLift LeanIn.Task.Cancel.new
  let sharedPush ← LeanIn.Task.Async.resumeShared
  let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal bodyStarted
      let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
      pure (Except.ok () : Except IO.Error Unit))
    (do
      cfTaskSignal baseEntered
      cfTaskWait baseGate
      monadLift (baseFinals.modify (· + 1) : IO Unit)))
  cfTaskWait bodyStarted
  let cancelThread ← monadLift (IO.asTask (do
    let tid ← IO.getTID
    cancellerTid.set tid
    try
      LeanIn.Task.Task.cancel h sharedPush
        (Except.error (IO.userError "cf: CF7a child cancelled") : Except IO.Error Unit)
    catch e =>
      cancelErr.set (some (toString e))
    let _ ← LeanIn.Task.Join.resolveFirst? cancelDoneCell sharedPush ()
    pure ()) _root_.Task.Priority.dedicated)
  let _ ← LeanIn.Task.Async.await (⟨cancelDoneCell, cancelDoneTok⟩ : LeanIn.Task.Task Unit)
  let _ ← monadLift (IO.wait cancelThread : IO (Except IO.Error Unit))
  match ← monadLift (cancelErr.get : IO (Option String)) with
  | some e => monadLift (throw (IO.userError s!"cf: CF7a cancel thread failed: {e}") : IO Unit)
  | none => pure ()
  cfTaskWait baseEntered
  let regTid ← monadLift (IO.getTID : IO UInt64)
  let cleanup : LeanIn.Task.Async Unit := do
    cfTaskSignal cleanupEntered
    cfTaskWait cleanupGate
    monadLift (cleanupTid.set (← IO.getTID) : IO Unit)
    let bodySet ← monadLift ((do let b ← LeanIn.Task.Cancel.isSet h.token; pure b) : IO Bool)
    monadLift (cleanupBodySet.set bodySet : IO Unit)
    monadLift (onCancelFinals.modify (· + 1) : IO Unit)
    cfTaskSignal cleanupDone
  let accepted ← LeanIn.Task.Task.onCancel h cleanup
  cfTaskWait cleanupEntered
  let probe ← LeanIn.Task.Async.spawn (do
    cfTaskSignal probeStarted
    let r ← LeanIn.Task.Task.awaitCleanup h
    monadLift (probeOutcome.set (some r) : IO Unit)
    pure ())
  cfTaskWait probeStarted
  let cellBefore ← monadLift (LeanIn.Task.Join.value? h.cell : IO (Option (Except IO.Error Unit)))
  let probeBefore ← monadLift (LeanIn.Task.Join.value? probe.cell : IO (Option Unit))
  let cellBeforeText := if cellBefore.isNone then "pending" else "settled"
  let cleanupBeforeText := if probeBefore.isNone then "pending" else "settled"
  cfTaskSignal cleanupGate
  cfTaskWait cleanupDone
  cfTaskSignal baseGate
  let _ ← LeanIn.Task.Async.await probe
  let probeResult ← monadLift (probeOutcome.get : IO (Option (Except IO.Error Unit)))
  let cellAfter ← monadLift (LeanIn.Task.Join.value? h.cell : IO (Option (Except IO.Error Unit)))
  let beforeSecond ← monadLift (onCancelFinals.get : IO Nat)
  let secondAccepted ← LeanIn.Task.Task.onCancel h (do
    monadLift (onCancelFinals.modify (· + 1) : IO Unit))
  let finalCount ← monadLift (onCancelFinals.get : IO Nat)
  let baseCount ← monadLift (baseFinals.get : IO Nat)
  let cleanupTidV ← monadLift (cleanupTid.get : IO UInt64)
  let cancellerTidV ← monadLift (cancellerTid.get : IO UInt64)
  let bodySet ← monadLift (cleanupBodySet.get : IO Bool)
  let ownerRoute := cleanupTidV == regTid && regTid != cancellerTidV
  let freshTokenEffect := bodySet && finalCount == 1
  let cellSettled := cellAfter.isSome
  let cleanupSettled := probeResult.isSome
  let cellOutcome := match cellAfter with
    | some r => cfKind r
    | none   => "pending"
  let cleanupOutcome := match probeResult with
    | some r => cfKind r
    | none   => "pending"
  monadLift (IO.println
    (s!"cf|case=CF7a|accepted={if accepted then "yes" else "no"}" ++
     s!"|finalizerCount={finalCount}" ++
     s!"|ownerRoute={if ownerRoute then "yes" else "no"}" ++
     s!"|freshTokenEffect={if freshTokenEffect then "yes" else "no"}" ++
     s!"|cellBeforeRelease={cellBeforeText}|cleanupBeforeRelease={cleanupBeforeText}" ++
     s!"|cellSettled={if cellSettled then "yes" else "no"}" ++
     s!"|cleanupSettled={if cleanupSettled then "yes" else "no"}" ++
     s!"|cellOutcome={cellOutcome}|cleanupOutcome={cleanupOutcome}" ++
     s!"|postSettlementAccepted={if secondAccepted then "yes" else "no"}" ++
     s!"|secondCleanupCount={finalCount - beforeSecond}" ++
     s!"|baseFinalizerCount={baseCount}") : IO Unit)

/-- The caller-supplied route for a CH1 handler: every delivered item is queued for deterministic draining
and counted, so a retry a retired registration must not receive is observable as zero deliveries. -/
private structure ChRoute where
  queue : Std.Mutex (List LeanIn.Task.Item)
  count : Std.Mutex Nat

private def ChRoute.new : IO ChRoute := do
  return { queue := ← Std.Mutex.new ([] : List LeanIn.Task.Item), count := ← Std.Mutex.new (0 : Nat) }

private def ChRoute.push (r : ChRoute) : LeanIn.Task.Item → BaseIO Unit := fun it => do
  r.queue.atomically do set ((← get) ++ [it])
  r.count.atomically do set ((← get) + 1)

private def ChRoute.countOf (r : ChRoute) : IO Nat := r.count.atomically do get

private def ChRoute.resetCount (r : ChRoute) : IO Unit := r.count.atomically do set 0

private partial def ChRoute.drain (r : ChRoute) : IO Unit := do
  let items ← r.queue.atomically do
    let xs ← get
    set ([] : List LeanIn.Task.Item)
    pure xs
  if items.isEmpty then pure ()
  else
    for it in items do it.fire
    ChRoute.drain r

/-- One CH1 suspension form: the operation that parks, the natural release, and a form-specific observation. -/
private structure Ch1Suspended where
  suspend : LeanIn.Task.Async Unit
  release : ChRoute → IO Unit
  observe : ChRoute → IO String

private structure Ch1Phase where
  stage : Bool
  cellOutcome : String
  cleanupCount : Nat
  cleanupOutcome : String
  postSteps : Nat
  deliveries : Nat
  cleanupBeforeSettlement : Bool
  extra : String

private structure Ch1Result where
  form : String
  cancelled : Ch1Phase
  control : Ch1Phase

private def ch1RunPhase (form : String) (route : ChRoute) (s : Ch1Suspended)
    (cancel : Bool) : IO Ch1Phase := do
  let stageC ← LeanIn.Task.Sync.Channel.new Unit 1
  let postSteps ← IO.mkRef (0 : Nat)
  let cleanupCount ← IO.mkRef (0 : Nat)
  let cellPendingAtCleanup ← IO.mkRef false
  let cell ← LeanIn.Task.Join.new (α := Except IO.Error Unit)
  let tok ← LeanIn.Task.Cancel.new
  let h : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, tok⟩
  let push := ChRoute.push route
  let body : LeanIn.Task.Async (Except IO.Error Unit) := do
    match ← LeanIn.Task.Sync.Channel.send stageC () with
    | .sent => pure ()
    | _ => monadLift (throw (IO.userError "ch: CH1 stage signal was refused") : IO Unit)
    let _ ← s.suspend
    monadLift (postSteps.modify (· + 1) : IO Unit)
    pure (Except.ok ())
  let prog : LeanIn.Task.Async (Except IO.Error Unit) :=
    LeanIn.Task.Async.«finally» body (do
      let pending? ← monadLift (LeanIn.Task.Join.value? h.cell : IO (Option (Except IO.Error Unit)))
      monadLift (cellPendingAtCleanup.set pending?.isNone : IO Unit)
      monadLift (cleanupCount.modify (· + 1) : IO Unit))
  let ctx := LeanIn.Task.Ctx.unbound tok push
  prog.step (fun v ctx' => LeanIn.Task.settleCompleted h ctx'.resume v) ctx
  let stageRead ← LeanIn.Task.Sync.Channel.tryRecv stageC push
  let stageOk := match stageRead with | .value () => true | _ => false
  let extra : String := ""
  if cancel then
    LeanIn.Task.Task.cancel h push
      (Except.error (IO.userError s!"ch: CH1 {form} cancelled") : Except IO.Error Unit)
    ChRoute.drain route
    let cleanupRef ← IO.mkRef (none : Option (Except IO.Error Unit))
    (LeanIn.Task.Task.awaitCleanup h).step (fun r _ => cleanupRef.set (some r))
      (LeanIn.Task.Ctx.unbound tok push)
    let cleanupOutcome := match ← cleanupRef.get with
      | some r => cfKind r
      | none   => "pending"
    ChRoute.resetCount route
    s.release route
    let deliveries ← ChRoute.countOf route
    ChRoute.drain route
    let post ← postSteps.get
    let cellAfter ← LeanIn.Task.Join.value? h.cell
    let cellOutcome := match cellAfter with | some r => cfKind r | none => "pending"
    let cleanups ← cleanupCount.get
    let pendingAtCleanup ← cellPendingAtCleanup.get
    let obs ← s.observe route
    return { stage := stageOk, cellOutcome, cleanupCount := cleanups, cleanupOutcome,
             postSteps := post, deliveries, cleanupBeforeSettlement := pendingAtCleanup, extra := obs }
  else
    ChRoute.resetCount route
    s.release route
    let deliveries ← ChRoute.countOf route
    ChRoute.drain route
    let post ← postSteps.get
    let cellAfter ← LeanIn.Task.Join.value? h.cell
    let cellOutcome := match cellAfter with | some r => cfKind r | none => "pending"
    let cleanups ← cleanupCount.get
    let pendingAtCleanup ← cellPendingAtCleanup.get
    let cleanupOutcome : String := "ok"
    return { stage := stageOk, cellOutcome, cleanupCount := cleanups, cleanupOutcome,
             postSteps := post, deliveries, cleanupBeforeSettlement := pendingAtCleanup, extra }

private def ch1Form (form : String) (setup : IO Ch1Suspended) : IO Unit := do
  let routeC ← ChRoute.new
  let suspendC ← setup
  let cancelled ← ch1RunPhase form routeC suspendC true
  let routeT ← ChRoute.new
  let suspendT ← setup
  let control ← ch1RunPhase form routeT suspendT false
  IO.println
    (s!"record:cancelhandler|case=CH1|form={form}" ++
     s!"|stage={if cancelled.stage then "yes" else "no"}" ++
     s!"|cellOutcome={cancelled.cellOutcome}|cleanupCount={cancelled.cleanupCount}" ++
     s!"|cleanupOutcome={cancelled.cleanupOutcome}|postSteps={cancelled.postSteps}" ++
     s!"|deliveries={cancelled.deliveries}" ++
     s!"|cleanupBeforeSettlement={if cancelled.cleanupBeforeSettlement then "yes" else "no"}" ++
     s!"|controlDeliveries={control.deliveries}" ++
     s!"|controlPostSteps={control.postSteps}|controlOutcome={control.cellOutcome}" ++
     s!"|controlCleanupCount={control.cleanupCount}" ++
     s!"|controlStage={if control.stage then "yes" else "no"}" ++
     cancelled.extra)

/-- The never-parked control handler: it completes inline on the same counted route, and its settlement
delivers one continuation item, proving the route detector sees deliveries. -/
private def ch1NeverParkedControl : IO Unit := do
  let route ← ChRoute.new
  let push := ChRoute.push route
  let steps ← IO.mkRef (0 : Nat)
  let observed ← IO.mkRef false
  let cell ← LeanIn.Task.Join.new (α := Except IO.Error Unit)
  let tok ← LeanIn.Task.Cancel.new
  let h : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, tok⟩
  let watchCtx := LeanIn.Task.Ctx.unbound tok push
  LeanIn.Task.Join.onReady h.cell watchCtx (fun _ _ => observed.set true)
  let body : LeanIn.Task.Async (Except IO.Error Unit) := do
    monadLift (steps.modify (· + 1) : IO Unit)
    pure (Except.ok ())
  body.step (fun v ctx' => LeanIn.Task.settleCompleted h ctx'.resume v) watchCtx
  let deliveries ← ChRoute.countOf route
  ChRoute.drain route
  let obs ← observed.get
  let stepCount ← steps.get
  IO.println
    (s!"record:cancelhandler|case=CH1|form=control" ++
     s!"|delivered={if obs then "yes" else "no"}" ++
     s!"|deliveries={deliveries}" ++
     s!"|steps={stepCount}")

/-- **CH1 observation mode.** Runs a fresh phase per Task-layer suspension form: a handler signals the stage
channel in its step immediately before parking, is cancelled from outside its step through public `Task.cancel`,
and then the suspension is released naturally. A same-form uncancelled control proves the route detector sees
deliveries. Every observation is printed as a `record:cancelhandler|case=CH1|` line. -/
private def cancelHandlerCH1 : IO UInt32 := do
  ch1Form "await" (do
    let targetCell ← LeanIn.Task.Join.new (α := Unit)
    let targetTok ← LeanIn.Task.Cancel.new
    let target : LeanIn.Task.Task Unit := ⟨targetCell, targetTok⟩
    return {
      suspend := (do let _ ← LeanIn.Task.Async.await target; pure ())
      release := fun route => do let _ ← LeanIn.Task.Join.resolveFirst? targetCell route.push (); pure ()
      observe := fun _ => pure "" })
  ch1Form "select" (do
    let c1 ← LeanIn.Task.Join.new (α := Unit)
    let t1 ← LeanIn.Task.Cancel.new
    let c2 ← LeanIn.Task.Join.new (α := Unit)
    let t2 ← LeanIn.Task.Cancel.new
    let h1 : LeanIn.Task.Task Unit := ⟨c1, t1⟩
    let h2 : LeanIn.Task.Task Unit := ⟨c2, t2⟩
    return {
      suspend := (do let _ ← LeanIn.Task.select h1 [h2]; pure ())
      release := fun route => do let _ ← LeanIn.Task.Join.resolveFirst? c1 route.push (); pure ()
      observe := fun _ => pure "" })
  ch1Form "channel-recv" (do
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    return {
      suspend := (do let _ ← LeanIn.Task.Sync.Channel.recv ch; pure ())
      release := fun route => do let _ ← LeanIn.Task.Sync.Channel.trySend ch 42 route.push; pure ()
      observe := fun route => do
        let r ← LeanIn.Task.Sync.Channel.tryRecv ch route.push
        pure (match r with
          | .value v => s!"|valueAfterCancel={v}"
          | .empty   => "|valueAfterCancel=empty"
          | .closed  => "|valueAfterCancel=closed") })
  ch1Form "channel-send" (do
    let ch ← LeanIn.Task.Sync.Channel.new Nat 1
    let _ ← LeanIn.Task.Sync.Channel.trySend ch 1 (fun _ => (pure () : BaseIO Unit))
    return {
      suspend := (do let _ ← LeanIn.Task.Sync.Channel.send ch 2; pure ())
      release := fun route => do let _ ← LeanIn.Task.Sync.Channel.tryRecv ch route.push; pure ()
      observe := fun route => do
        let r ← LeanIn.Task.Sync.Channel.tryRecv ch route.push
        pure (match r with
          | .value v => s!"|queueAfterCancel=value:{v}"
          | .empty   => "|queueAfterCancel=empty"
          | .closed  => "|queueAfterCancel=closed") })
  ch1Form "mutex" (do
    let m ← LeanIn.Task.Sync.Mutex.new
    let _ ← LeanIn.Task.Sync.Mutex.tryLock m
    return {
      suspend := (do let _ ← LeanIn.Task.Sync.Mutex.lock m; pure ())
      release := fun route => LeanIn.Task.Sync.Mutex.unlock m route.push
      observe := fun _ => do
        let free ← LeanIn.Task.Sync.Mutex.tryLock m
        pure s!"|permitAfterCancel={if free then "yes" else "no"}" })
  ch1Form "semaphore" (do
    let sem ← LeanIn.Task.Sync.Semaphore.new 1
    let _ ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
    return {
      suspend := (do let _ ← LeanIn.Task.Sync.Semaphore.acquire sem; pure ())
      release := fun route => LeanIn.Task.Sync.Semaphore.release sem route.push
      observe := fun _ => do
        let free ← LeanIn.Task.Sync.Semaphore.tryAcquire sem
        pure s!"|permitAfterCancel={if free then "yes" else "no"}" })
  ch1Form "waitgroup" (do
    let wg ← LeanIn.Task.Sync.WaitGroup.new
    LeanIn.Task.Sync.WaitGroup.add wg 1
    return {
      suspend := LeanIn.Task.Sync.WaitGroup.wait wg
      release := fun _ => LeanIn.Task.Sync.WaitGroup.done wg
      observe := fun _ => do
        let pending ← LeanIn.Task.Sync.WaitGroup.pending wg
        pure s!"|pendingAfterCancel={pending}" })
  ch1NeverParkedControl
  return 0

/-- The child's first step: announce that it has started, then park. The announcement resumes a parked
parent through the connection's owner route; the parent therefore cancels a child whose body has run. -/
private def cfSignalStart (pc : Runtime.PinnedConn) (started : IO.Ref Bool)
    (resumeCell : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    Runtime.Pinned Unit :=
  cfOwnerIO pc do
    started.set true
    match ← resumeCell.get with
    | some resume => resume (.value ())
    | none => pure ()

/-- The parent's wait for the child's start: park until the child announces, or read the announcement the
child made before this step ran. -/
private def cfAwaitStart (pc : Runtime.PinnedConn) (started : IO.Ref Bool)
    (resumeCell : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    Runtime.Pinned Unit := do
  let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    if ← started.get then
      resume (.value ())
    else
      resumeCell.set (some resume))
  pure ()

/-- Publish a parked finalizer's resume callback and mark the cleanup entered, under the gate lock. -/
private def cfGateEnter (m : Std.BaseMutex) (cv : Std.Condvar) (entered : IO.Ref Bool)
    (resumeCell : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit)))
    (resume : Runtime.PinnedConn.LeafResult Unit → IO Unit) : IO Unit := do
  Std.BaseMutex.lock m
  resumeCell.set (some resume)
  entered.set true
  Std.Condvar.notifyAll cv
  Std.BaseMutex.unlock m

/-- Mark the child's cell observed and release any gate waiter. -/
private def cfGateSettle (m : Std.BaseMutex) (cv : Std.Condvar) (settled : IO.Ref Bool) : IO Unit := do
  Std.BaseMutex.lock m
  settled.set true
  Std.Condvar.notifyAll cv
  Std.BaseMutex.unlock m

/-- Release a parked finalizer exactly once, or return when the child settled without one. The predicate
uses the two events in the order the contract distinguishes: an entered finalizer is released; a child
that settled with no finalizer is not. -/
private def cfGateRelease (m : Std.BaseMutex) (cv : Std.Condvar) (entered settled : IO.Ref Bool)
    (resumeCell : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))) : IO Unit := do
  Std.BaseMutex.lock m
  Std.Condvar.waitUntil cv m (do return (← entered.get) || (← settled.get))
  let e ← entered.get
  let s ← settled.get
  let r? ← resumeCell.get
  Std.BaseMutex.unlock m
  if e && !s then
    match r? with
    | some resume => resume (.value ())
    | none => pure ()

/-- Wait for a gated finalizer to enter, resume the handler's parked step once, and release the finalizer once.
A child that settled before the finalizer entered is left unreleased, matching `cfGateRelease`. The handler's
resume is committed before the finalizer's, so the handler reaches its accessor poll while the finalizer still
holds its counted slot; publication then wakes the parked accessor. -/
private def cfGateStage (m : Std.BaseMutex) (cv : Std.Condvar) (entered settled : IO.Ref Bool)
    (handlerResume : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit)))
    (finalizerResume : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))) : IO Unit := do
  Std.BaseMutex.lock m
  Std.Condvar.waitUntil cv m (do return (← entered.get) || (← settled.get))
  let e ← entered.get
  let s ← settled.get
  if !e || s then
    Std.BaseMutex.unlock m
    return
  Std.Condvar.waitUntil cv m (do return (← handlerResume.get).isSome || (← settled.get))
  let h? ← handlerResume.get
  let settledNow ← settled.get
  let r? ← finalizerResume.get
  Std.BaseMutex.unlock m
  if settledNow then
    return
  match h? with
  | some resume => resume (.value ())
  | none => pure ()
  match r? with
  | some resume => resume (.value ())
  | none => pure ()

/-- Park the handler's step until the gate coordinator resumes it once the gated finalizer has entered. -/
private def cfGateHandlerWait (m : Std.BaseMutex) (cv : Std.Condvar)
    (handlerResume : IO.Ref (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit)))
    (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    Std.BaseMutex.lock m
    handlerResume.set (some resume)
    Std.Condvar.notifyAll cv
    Std.BaseMutex.unlock m)
  pure ()

/-- The worker index whose carrier thread this is, mapped through the executor's per-carrier meters. -/
private def cfWorkerOf (e : Sched.Executor LeanIn.Task.Item 256) : IO (Option Nat) := do
  let tid := (← IO.getTID).toNat
  match ← e.metrics with
  | some cs =>
      let tids := cs.map (fun c => c.tid.toNat)
      let rec go (i : Nat) : List Nat → Option Nat
        | [] => none
        | t :: rest => if t == tid then some i else go (i + 1) rest
      pure (go 0 tids)
  | none => pure none

private def cfBumpDeliveries (m : Std.Mutex Nat) : IO Unit :=
  m.atomically do modify (· + 1)

private def cfReadDeliveries (m : Std.Mutex Nat) : IO Nat :=
  m.atomically do get

/-- Await the child's public cleanup accessor through the shared route and return its result as an `Except`.
`delivered` runs on the step that receives the accessor's value, before the result is handed back. -/
private def cfAwaitCleanup {α : Type} (child : Runtime.PinnedTask α)
    (delivered : IO Unit) : Runtime.Pinned (Except IO.Error Unit) :=
  Runtime.Pinned.awaitShared
    (Runtime.Shared.ofEAsync (do
      let r ← LeanIn.Task.EAsync.ofAsync (Runtime.PinnedTask.awaitCleanup child)
      monadLift delivered
      pure r))

/-- Run one pinned cancellation-finalizer record on one pinned connection. -/
private def cancelFinalizerPinned (scenario : String) : IO UInt32 := do
  let addrCell ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let announced ← IO.mkRef false
  let announceM ← Std.BaseMutex.new
  let announceCv ← Std.Condvar.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    Std.BaseMutex.lock announceM
    addrCell.set (some addr)
    announced.set true
    Std.Condvar.notifyAll announceCv
    Std.BaseMutex.unlock announceM
  let gateM ← Std.BaseMutex.new
  let gateCv ← Std.Condvar.new
  let gateEntered ← IO.mkRef false
  let gateSettled ← IO.mkRef false
  let gateResume ← IO.mkRef (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let gateHandlerResume ← IO.mkRef (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let gateWaiter? ←
    if scenario == "CF2" then
      some <$> IO.asTask (cfGateRelease gateM gateCv gateEntered gateSettled gateResume)
        _root_.Task.Priority.dedicated
    else if scenario == "CF6b" || scenario == "CF6c" || scenario == "CF9b" || scenario == "CF9c" then
      some <$> IO.asTask
        (cfGateStage gateM gateCv gateEntered gateSettled gateHandlerResume gateResume)
        _root_.Task.Priority.dedicated
    else pure none
  let startedRef ← IO.mkRef false
  let startResumeRef ← IO.mkRef (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let stepsRef ← IO.mkRef (0 : Nat)
  let finalsRef ← IO.mkRef (0 : Nat)
  let bodyTidRef ← IO.mkRef (0 : Nat)
  let finalTidRef ← IO.mkRef (0 : Nat)
  let e ←
    if scenario == "CF6b" then
      Sched.Executor.newMetered LeanIn.Task.Item 256 1
    else
      Sched.Executor.new LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc =>
    match scenario with
    | "CF1" => do
        let childBody : Runtime.Pinned Unit := do
          cfOwnerIO pc do
            stepsRef.modify (· + 1)
            bodyTidRef.set (← IO.getTID).toNat
          cfSignalStart pc startedRef startResumeRef
          Runtime.Pinned.sleep cfFakeClock 1000
          cfOwnerIO pc (stepsRef.modify (· + 1))
        let fin : Runtime.Pinned Unit := cfOwnerIO pc do
          finalTidRef.set (← IO.getTID).toNat
          finalsRef.modify (· + 1)
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody fin)
        cfAwaitStart pc startedRef startResumeRef
        Runtime.Pinned.cancel child (IO.userError "cf: CF1 child cancelled")
        let kind ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        cfOwnerIO pc do
          let c ← finalsRef.get
          let s ← stepsRef.get
          let b ← bodyTidRef.get
          let f ← finalTidRef.get
          let same := if b != 0 && b == f then "yes" else "no"
          IO.println
            s!"cf|case=CF1|finalizerCount={c}|bodySteps={s}|outcome={cfKind kind}|outcomeError={cfErrorText kind}|bodyTid={b}|finalizerTid={f}|sameThread={same}"
    | "CF2" => do
        let childBody : Runtime.Pinned Unit := do
          cfSignalStart pc startedRef startResumeRef
          cfOwnerIO pc (stepsRef.modify (· + 1))
          Runtime.Pinned.sleep cfFakeClock 1000
          cfOwnerIO pc (stepsRef.modify (· + 1))
        let fin : Runtime.Pinned Unit := do
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
            cfGateEnter gateM gateCv gateEntered gateResume resume)
          cfOwnerIO pc (finalsRef.modify (· + 1))
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody fin)
        cfAwaitStart pc startedRef startResumeRef
        Runtime.Pinned.cancel child (IO.userError "cf: CF2 child cancelled")
        let kind ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        cfOwnerIO pc do
          cfGateSettle gateM gateCv gateSettled
          let c ← finalsRef.get
          let observed := if c > 0 then "yes" else "no"
          IO.println
            s!"cf|case=CF2|finalizerCount={c}|cleanupBeforeSettle={observed}|outcome={cfKind kind}|outcomeError={cfErrorText kind}"
    | "CF3" => do
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.ret (7 : Nat))
        let before ← Runtime.Pinned.await child
        Runtime.Pinned.cancel child (IO.userError "cf: CF3 late cancellation")
        let gate ← Runtime.Pinned.spawn (Runtime.Pinned.ret ())
        let _ ← Runtime.Pinned.await gate
        let after ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Nat) from do
            let v ← Runtime.Pinned.await child
            pure (Except.ok v))
          (fun e => pure (Except.error e))
        let afterText := match after with
          | .ok v => s!"value:{v}"
          | .error (.userError _) => "userError"
          | .error _ => "otherError"
        cfOwnerIO pc (IO.println s!"cf|case=CF3|before={before}|afterCancel={afterText}")
    | "CF9a" => do
        let fin : Runtime.Pinned Unit := cfOwnerIO pc (finalsRef.modify (· + 1))
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally (Runtime.Pinned.ret (5 : Nat)) fin)
        let before ← Runtime.Pinned.await child
        Runtime.Pinned.cancel child (IO.userError "cf: CF9a late cancellation")
        let gate ← Runtime.Pinned.spawn (Runtime.Pinned.ret ())
        let _ ← Runtime.Pinned.await gate
        let after ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Nat) from do
            let v ← Runtime.Pinned.await child
            pure (Except.ok v))
          (fun e => pure (Except.error e))
        let afterText := match after with
          | .ok v => s!"value:{v}"
          | .error (.userError _) => "userError"
          | .error _ => "otherError"
        cfOwnerIO pc do
          let c ← finalsRef.get
          IO.println
            s!"cf|case=CF9a|before={before}|afterCancel={afterText}|finalizerCount={c}"
    | "CF9f" => do
        let fin : Runtime.Pinned Unit := do
          cfOwnerIO pc (finalsRef.modify (· + 1))
          throw (.userError "cf: CF9f finalizer failed")
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally (Runtime.Pinned.ret ()) fin)
        let first ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        Runtime.Pinned.cancel child (IO.userError "cf: CF9f late cancellation")
        let gate ← Runtime.Pinned.spawn (Runtime.Pinned.ret ())
        let _ ← Runtime.Pinned.await gate
        let second ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        let cleanup ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.awaitShared
              (Runtime.Shared.ofEAsync (Runtime.PinnedTask.awaitCleanup child))
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        cfOwnerIO pc do
          let c ← finalsRef.get
          IO.println
            s!"cf|case=CF9f|finalizerCount={c}|outcome={cfKind first}|outcomeError={cfErrorText first}|afterCancel={cfKind second}|afterCancelError={cfErrorText second}|cleanupOutcome={cfKind cleanup}"
    | "CF4" => do
        let deliveriesM ← cfOwnerIO pc (Std.Mutex.new (0 : Nat))
        let childBody : Runtime.Pinned Unit := do
          cfSignalStart pc startedRef startResumeRef
          Runtime.Pinned.sleep cfFakeClock 1000
        let fin : Runtime.Pinned Unit := do
          cfOwnerIO pc (finalsRef.modify (· + 1))
          throw (.userError "cf: CF4 finalizer failed")
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody fin)
        cfAwaitStart pc startedRef startResumeRef
        Runtime.Pinned.cancel child (IO.userError "cf: CF4 child cancelled")
        let cell ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        let cleanup ← cfAwaitCleanup child (cfBumpDeliveries deliveriesM)
        cfOwnerIO pc do
          let c ← finalsRef.get
          let d ← cfReadDeliveries deliveriesM
          IO.println
            s!"cf|case=CF4|finalizerCount={c}|cellOutcome={cfKind cell}|cellError={cfErrorText cell}|cleanupOutcome={cfKind cleanup}|cleanupError={cfErrorText cleanup}|deliveries={d}"
    | "CF6b" => do
        let callerW ← cfOwnerIO pc (cfWorkerOf e)
        let callerText := match callerW with
          | some n => toString n
          | none => "none"
        let deliveriesM ← cfOwnerIO pc (Std.Mutex.new (0 : Nat))
        let resumedM ← cfOwnerIO pc (Std.Mutex.new "-")
        let childBody : Runtime.Pinned Unit := do
          cfSignalStart pc startedRef startResumeRef
          Runtime.Pinned.sleep cfFakeClock 1000
        let fin : Runtime.Pinned Unit := do
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
            cfGateEnter gateM gateCv gateEntered gateResume resume)
          cfOwnerIO pc (finalsRef.modify (· + 1))
          throw (.userError "cf: CF6b finalizer failed")
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody fin)
        cfAwaitStart pc startedRef startResumeRef
        Runtime.Pinned.cancel child (IO.userError "cf: CF6b child cancelled")
        cfGateHandlerWait gateM gateCv gateHandlerResume pc
        let cleanup ← cfAwaitCleanup child (show IO Unit from do
          let w? ← cfWorkerOf e
          resumedM.atomically do set (match w? with
            | some n => toString n
            | none => "none")
          cfBumpDeliveries deliveriesM)
        cfOwnerIO pc do
          let entered ← gateEntered.get
          let d ← cfReadDeliveries deliveriesM
          let resumed ← resumedM.atomically do pure (← get)
          let finText := if entered then "yes" else "no"
          IO.println
            s!"cf|case=CF6b|finEntered={finText}|cleanupOutcome={cfKind cleanup}|cleanupError={cfErrorText cleanup}|deliveries={d}|callerWorker={callerText}|resumedWorker={resumed}"
    | "CF6c" => do
        let deliveriesM ← cfOwnerIO pc (Std.Mutex.new (0 : Nat))
        let fin : Runtime.Pinned Unit := do
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
            cfGateEnter gateM gateCv gateEntered gateResume resume)
          cfOwnerIO pc (finalsRef.modify (· + 1))
        let child ← Runtime.Pinned.spawn
          (Runtime.Pinned.finally (Runtime.Pinned.ret ()) fin)
        cfGateHandlerWait gateM gateCv gateHandlerResume pc
        let cleanup ← cfAwaitCleanup child (cfBumpDeliveries deliveriesM)
        let task ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        cfOwnerIO pc do
          let c ← finalsRef.get
          let d ← cfReadDeliveries deliveriesM
          IO.println
            s!"cf|case=CF6c|liveCleanup={cfKind cleanup}|finalizerCount={c}|taskOutcome={cfKind task}|deliveries={d}"
    | "CF9b" => do
        let childBody : Runtime.Pinned Unit := do
          cfSignalStart pc startedRef startResumeRef
          Runtime.Pinned.sleep cfFakeClock 1000
        let fin : Runtime.Pinned Unit := do
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
            cfGateEnter gateM gateCv gateEntered gateResume resume)
          cfOwnerIO pc (finalsRef.modify (· + 1))
          throw (.userError "cf: CF9b finalizer failed")
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody fin)
        cfAwaitStart pc startedRef startResumeRef
        Runtime.Pinned.cancel child (IO.userError "cf: CF9b child cancelled")
        cfGateHandlerWait gateM gateCv gateHandlerResume pc
        let cleanup ← cfAwaitCleanup child (pure () : IO Unit)
        let cell ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        cfOwnerIO pc do
          let c ← finalsRef.get
          IO.println
            s!"cf|case=CF9b|finalizerCount={c}|cellOutcome={cfKind cell}|cellError={cfErrorText cell}|cleanupOutcome={cfKind cleanup}|cleanupError={cfErrorText cleanup}"
    | "CF9c" => do
        let childBody : Runtime.Pinned Unit := do
          cfSignalStart pc startedRef startResumeRef
          Runtime.Pinned.sleep cfFakeClock 1000
        let fin : Runtime.Pinned Unit := do
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
            cfGateEnter gateM gateCv gateEntered gateResume resume)
          cfOwnerIO pc (finalsRef.modify (· + 1))
        let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody fin)
        cfAwaitStart pc startedRef startResumeRef
        Runtime.Pinned.cancel child (IO.userError "cf: CF9c child cancelled")
        cfGateHandlerWait gateM gateCv gateHandlerResume pc
        let cleanup ← cfAwaitCleanup child (pure () : IO Unit)
        let cell ← Runtime.Pinned.handle
          (show Runtime.Pinned (Except IO.Error Unit) from do
            let _ ← Runtime.Pinned.await child
            pure (Except.ok ()))
          (fun e => pure (Except.error e))
        cfOwnerIO pc do
          let c ← finalsRef.get
          IO.println
            s!"cf|case=CF9c|finalizerCount={c}|cellOutcome={cfKind cell}|cellError={cfErrorText cell}|cleanupOutcome={cfKind cleanup}|cleanupError={cfErrorText cleanup}"
    | _ =>
        cfOwnerIO pc (IO.println s!"cf|case={scenario}|unknown=1")
  let hooks ← Runtime.Hooks.new
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true
      announce body
    match outcome with
    | .ok () => pure ()
    | .error err => IO.println s!"cf|case={scenario}|server=failed|message={toString err}")
    _root_.Task.Priority.dedicated
  Std.BaseMutex.lock announceM
  Std.Condvar.waitUntil announceCv announceM (do return (← announced.get))
  Std.BaseMutex.unlock announceM
  match ← addrCell.get with
  | none =>
    IO.println s!"cf|case={scenario}|setup=no-address"
    return 2
  | some addr =>
    let client ← IO.asTask (do
      Std.Async.Async.block do
        let c ← Std.Async.TCP.Socket.Client.mk
        c.connect addr
        c.shutdown) _root_.Task.Priority.dedicated
    let _ ← IO.wait server
    let _ ← IO.wait client
    match gateWaiter? with
    | some w =>
        cfGateSettle gateM gateCv gateSettled
        let _ ← IO.wait w
        pure ()
    | none => pure ()
    return 0

/-- Dispatch one cancellation-finalizer record. The `Task.Async` cases run their own script on a fresh
executor; every other selector keeps the pinned owner-route harness above. -/
private def cancelFinalizer (args : List String) : IO UInt32 := do
  let scenario := args.head?.getD "CF1"
  match scenario with
  | "CF5" => cfRunTaskScript cfRaceRecord
  | "CF-drain" => cfRunTaskScript cfDrainRecord
  | "CF7a" => cfRunTaskScript cf7aRecord
  | "CF7b" => cfRunTaskScript cfCancelWhileGatedRecord
  | "CF11" => cfRunTaskScript cfEntryObserverRecord
  | "CF12" => cfRunTaskScript cfCleanupDeliveryRecord
  | _ => cancelFinalizerPinned scenario

/-! ## Cross-carrier cancellation record (CS1)

One metered two-carrier executor serves one public group route. The connection accepted by worker `0` spawns a
single pending `Pinned.sleep` child on a fake clock that never fires, publishes the child's handle, and parks in
a public `awaitLeaf`; the connection accepted by worker `1` invokes the public `Pinned.cancelShared` on that
handle and awaits the public `Pinned.detach` outcome. Both handlers are public `Runtime.serveGroupCarriers`
bodies, and the request runs on the requester's own step: the record binds the cancellation to the owner's lane
with `Snapshot.pinnedTaken`, read before and after the detached child outcome, and reports the observed worker
indices from `Executor.metrics`. No finalizer and no other owner-lane work exist between the two readings. -/

/-- One signal the record's control thread and the two handlers share. -/
private structure CsEvent where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def CsEvent.new : IO CsEvent :=
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def CsEvent.signal (ev : CsEvent) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def CsEvent.wait (ev : CsEvent) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- A clock whose timers never fire. `scheduleCancel` marks the child as parked: the sleep has registered its
cancellation hook, so nothing else will enqueue work for the target before the request is made. -/
private def csClock (scheduled : CsEvent) : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => do
      CsEvent.signal scheduled
      pure (pure ())
  , swept := false }

/-- The worker index whose carrier thread this is, mapped through the executor's own per-carrier meters. -/
private def csWorkerOf (e : Sched.Executor LeanIn.Task.Item 256) : IO (Option Nat) := do
  let tid := (← IO.getTID).toNat
  match ← e.metrics with
  | some cs =>
      let tids := cs.map (fun c => c.tid.toNat)
      let rec go (i : Nat) : List Nat → Option Nat
        | [] => none
        | t :: rest => if t == tid then some i else go (i + 1) rest
      pure (go 0 tids)
  | none => pure none

/-- Lift one observation into the shared computation. -/
private def csIo {α : Type} (act : IO α) : Runtime.Shared (Except IO.Error α) :=
  Runtime.Shared.ofEAsync (LeanIn.Task.EAsync.ofAsync ⟨fun k ctx => do k (← act) ctx⟩)

private def csNatText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def csNatList (xs : List Nat) : String :=
  String.intercalate "," (xs.map toString)

/-- The shared state the public route's two handlers and the control thread read. -/
private structure Cs1 where
  executor      : Sched.Executor LeanIn.Task.Item 256
  ownerWorker   : Std.Mutex (Option Nat)
  requestWorker : Std.Mutex (Option Nat)
  task          : Std.Mutex (Option (Runtime.PinnedTask Unit))
  release       : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
  published     : CsEvent
  parked        : CsEvent
  scheduled     : CsEvent
  requestDone   : CsEvent
  firstCancel   : Std.Mutex (Option String)
  childOutcome  : Std.Mutex (Option String)
  taken         : Std.Mutex (Option (List Nat × List Nat))
  claimed       : IO.Ref (Bool × Bool)

/-- Claim one of the two roles; a connection that is not the first on its worker leaves the route unused. -/
private def csClaim (b : Cs1) (owner : Bool) : IO Bool :=
  b.claimed.modifyGet fun (o, r) =>
    if owner then
      (if o then (false, (o, r)) else (true, (true, r)))
    else
      (if r then (false, (o, r)) else (true, (o, true)))

/-- The owner handler: publish one pending child and park in a public leaf until the control releases it. -/
private def csOwnerRole (b : Cs1) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let w ← cfOwnerIO pc (csWorkerOf b.executor)
  cfOwnerIO pc (b.ownerWorker.atomically do set w)
  let task ← Runtime.Pinned.spawn (Runtime.Pinned.sleep (csClock b.scheduled) 1000)
  cfOwnerIO pc (b.task.atomically do set (some task))
  cfOwnerIO pc (CsEvent.signal b.published)
  let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    b.release.atomically do set (some resume)
    CsEvent.signal b.parked)
  pure ()

/-- The request itself, on the requester's step: one public `Pinned.cancelShared`, then the public detached
child outcome, then the owner-lane reading that binds the action to the child's owner. -/
private def csRequest (b : Cs1) (task : Runtime.PinnedTask Unit) :
    Runtime.Shared (Except IO.Error Unit) := do
  let beforeE ← csIo (b.executor.snapshot)
  match beforeE with
  | .error err => pure (.error err)
  | .ok before =>
      let res ← Runtime.Pinned.cancelShared task (IO.userError "cs1: cancel the target child")
      let firstText := match res with
        | .ok () => "ok"
        | .error _ => "error"
      match res with
      | .error _ =>
          let _ ← csIo (do
            b.firstCancel.atomically do set (some firstText)
            CsEvent.signal b.requestDone)
          pure (.error (.userError "cs1: the target owner's route was not available"))
      | .ok () =>
          let outcome ← Runtime.Pinned.detach task
          let outcomeText := match outcome with
            | .ok () => "ok"
            | .error _ => "error"
          let afterE ← csIo (b.executor.snapshot)
          match afterE with
          | .error err => pure (.error err)
          | .ok after =>
              let _ ← csIo (do
                b.firstCancel.atomically do set (some firstText)
                b.childOutcome.atomically do set (some outcomeText)
                b.taken.atomically do set (some (before.pinnedTaken, after.pinnedTaken))
                CsEvent.signal b.requestDone)
              pure (.ok ())

/-- The requester handler: invoke the public crossing on the owner's published handle. -/
private def csRequesterRole (b : Cs1) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let w ← cfOwnerIO pc (csWorkerOf b.executor)
  cfOwnerIO pc (b.requestWorker.atomically do set w)
  let task? ← cfOwnerIO pc (b.task.atomically do pure (← get))
  match task? with
  | none => pure ()
  | some task =>
      let _ ← Runtime.Pinned.awaitShared (csRequest b task)
      pure ()

/-- One public handler: the first connection on each worker claims its role, later ones leave at once. -/
private def csBody (b : Cs1) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let w ← cfOwnerIO pc (csWorkerOf b.executor)
  match w with
  | some 0 =>
      if ← cfOwnerIO pc (csClaim b true) then csOwnerRole b pc else pure ()
  | some 1 =>
      if ← cfOwnerIO pc (csClaim b false) then csRequesterRole b pc else pure ()
  | _ => pure ()

/-- Run the cross-carrier cancellation record. Exit `0` once the single record is printed; a setup failure is
reported as its own record line so the contract shell can separate it from the scenario's assertion. -/
private def cancelSharedControl (args : List String) : IO UInt32 := do
  match args with
  | [] | ["CS1"] =>
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
    let hooks ← Runtime.Hooks.new
    let b : Cs1 :=
      { executor := e
      , ownerWorker := ← Std.Mutex.new (none : Option Nat)
      , requestWorker := ← Std.Mutex.new (none : Option Nat)
      , task := ← Std.Mutex.new (none : Option (Runtime.PinnedTask Unit))
      , release := ← Std.Mutex.new (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
      , published := ← CsEvent.new
      , parked := ← CsEvent.new
      , scheduled := ← CsEvent.new
      , requestDone := ← CsEvent.new
      , firstCancel := ← Std.Mutex.new (none : Option String)
      , childOutcome := ← Std.Mutex.new (none : Option String)
      , taken := ← Std.Mutex.new (none : Option (List Nat × List Nat))
      , claimed := ← IO.mkRef (false, false) }
    let addrCell ← IO.mkRef (none : Option Std.Net.SocketAddress)
    let announced ← IO.mkRef false
    let announceM ← Std.BaseMutex.new
    let announceCv ← Std.Condvar.new
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      Std.BaseMutex.lock announceM
      addrCell.set (some addr)
      announced.set true
      Std.Condvar.notifyAll announceCv
      Std.BaseMutex.unlock announceM
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => csBody b pc
    let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 2) true
        announce body
      match outcome with
      | .ok () => pure ()
      | .error err => throw err) _root_.Task.Priority.dedicated
    Std.BaseMutex.lock announceM
    Std.Condvar.waitUntil announceCv announceM (do return (← announced.get))
    let addr? ← addrCell.get
    Std.BaseMutex.unlock announceM
    match addr? with
    | none =>
      IO.println "cs|scenario=CS1|setup=no-address"
      return 2
    | some addr =>
      -- The acceptor's round-robin places the first connection on worker 0 and the second on worker 1:
      -- the first client waits until the owner's child has parked before the second is opened.
      let connect := fun () =>
        IO.asTask (do
          Std.Async.Async.block do
            let c ← Std.Async.TCP.Socket.Client.mk
            c.connect addr
            c.shutdown) _root_.Task.Priority.dedicated
      let client1 ← connect ()
      CsEvent.wait b.parked
      CsEvent.wait b.scheduled
      IO.println "cs|scenario=CS1|owner-ready=1"
      (← IO.getStdout).flush
      let client2 ← connect ()
      CsEvent.wait b.requestDone
      match ← IO.wait client2 with
      | .ok _ => pure ()
      | .error err => throw err
      let resume? ← b.release.atomically do pure (← get)
      match resume? with
      | some resume => resume (.value ())
      | none => pure ()
      match ← IO.wait client1 with
      | .ok _ => pure ()
      | .error err => throw err
      match ← IO.wait server with
      | .ok _ => pure ()
      | .error err => throw err
      let ownerW ← b.ownerWorker.atomically do pure (← get)
      let requestW ← b.requestWorker.atomically do pure (← get)
      let firstCancel ← b.firstCancel.atomically do pure (← get)
      let childOutcome ← b.childOutcome.atomically do pure (← get)
      let taken ← b.taken.atomically do pure (← get)
      match taken with
      | none =>
        IO.println s!"cs|scenario=CS1|ownerWorker={csNatText ownerW}|requestWorker={csNatText requestW}|firstCancelResult={firstCancel.getD "none"}|childOutcome={childOutcome.getD "none"}|setup=no-observation"
        return 2
      | some (beforeTaken, afterTaken) =>
        IO.println
          s!"cs|scenario=CS1|ownerWorker={csNatText ownerW}|requestWorker={csNatText requestW}|firstCancelResult={firstCancel.getD "none"}|childOutcome={childOutcome.getD "none"}|beforeTaken={csNatList beforeTaken}|afterTaken={csNatList afterTaken}"
        return 0
  | _ =>
    IO.eprintln "controls --cancel-shared takes CS1"
    return 2

/-! ## Cancellation-model records (CM1–CM4)

Each mode runs one deterministic public-runtime script on the pinned route and prints one `cm|` row per
script step. A runtime row is event-scoped: it carries the trace metadata (`token`, `step`, `event`,
`finalizer`) and only the measured values its event produces, in the frozen order. A key the event does
not measure is absent, not `-`; `-` is a field that does not apply to the step. The pure model driver
replays the same steps through `LeanIn.Model.Cancel` and prints the projection; model-only state stays on
the model rows and is not a runtime field.

CM1–CM3 record the counters and results the base publicly observes. CM4 records the real accessor's
no-claim return, the claimed child's cancellation-token identity, the target waiter's delivery, the
context it parked under and the actual cleanup result its continuation received. The CM4 target waiter is
registered from the caller's own `Pinned.finally` cleanup context — captured through the public
`Pinned.awaitShared` / `Shared.ofEAsync` pair — with only its `cancel` token replaced by the already
cancelled child token; the captured `resume` and `resumeShared` are wrapped only to count and delegate.
The `take/publish` row is written by a public `Runtime.spawnShared` sentinel enqueued from the child-cell
continuation, after the target waiter and before that sentinel resumes under the one-worker FIFO. -/

/-- A field that does not apply to the step. -/
private def cmNa : String := "-"

/-- The resume callback a parked pinned step publishes. -/
private abbrev CMResume := Runtime.PinnedConn.LeafResult Unit → IO Unit

/-- One `cm|` record: the trace metadata in the frozen order, then the event's own additions. `finalizer`
is the constant this trace's records name. -/
private def cmRecord (scenario token : String) (step : Nat) (event : String)
    (additions : List (String × String)) : String :=
  let common := s!"cm|case={scenario}|token={token}|step={step}|event={event}|finalizer=1"
  additions.foldl (fun acc (k, v) => acc ++ s!"|{k}={v}") common

/-- The preserved scalar slice of a `Task.Ctx`: the fields `Ctx.rebind` keeps. The route fields are
functions and are not comparable, so the parked-context observation is this projection of the captured
context, taken again from the context the delivery runs under. -/
private def cm4CtxLabel (ctx : Task.Ctx) : String :=
  let deadline := match ctx.«local».deadline with
    | some n => toString n
    | none   => "none"
  s!"known={ctx.workerKnown}/request={ctx.«local».requestId}/deadline={deadline}"

/-- **CM1.** The same-run ordinary control, then a cancelled pinned child.

The ordinary child's `finally` hook completes normally, so `normalSettlements` reads one and the
cancelled-child comparison is reached only after the finalizer path has run. The cancelled child
announces its start, parks on a clock that never fires, and is cancelled and observed. `awaitResult` is
emitted only on the two rows that read the cancelled handle's terminal await; `awaitError` is emitted
only on `cancel-await`, the row that reads that await's exact payload. -/
private def cm1Body (pc : Runtime.PinnedConn) (normal cancelled : IO.Ref Nat)
    (started : IO.Ref Bool) (startResume : IO.Ref (Option CMResume)) : Runtime.Pinned Unit := do
  let row (token : String) (step : Nat) (event : String) (awaitResult : Option String)
      (awaitError : Option String) : Runtime.Pinned Unit :=
    cfOwnerIO pc do
      let n ← normal.get
      let c ← cancelled.get
      let additions :=
        [("settlements", toString c), ("normalSettlements", toString n)] ++
          (match awaitResult with
           | some kind => [("awaitResult", kind)]
           | none      => []) ++
          (match awaitError with
           | some text => [("awaitError", text)]
           | none      => [])
      IO.println (cmRecord "CM1" token step event additions)
  let cn ← Runtime.Pinned.spawn (Runtime.Pinned.finally (Runtime.Pinned.ret ())
    (cfOwnerIO pc (normal.modify (· + 1))))
  row "1" 1 "ordinary-spawn" none none
  let _ ← Runtime.Pinned.await cn
  row "1" 2 "ordinary-await" none none
  let childBody : Runtime.Pinned Unit := do
    cfSignalStart pc started startResume
    Runtime.Pinned.sleep cfFakeClock 1000
  let cb ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody
    (cfOwnerIO pc (cancelled.modify (· + 1))))
  row "2" 3 "cancel-spawn" none none
  cfAwaitStart pc started startResume
  row "2" 4 "start" none none
  Runtime.Pinned.cancel cb (IO.userError "cm: CM1 child cancelled")
  row "2" 5 "cancel" none none
  let kind ← Runtime.Pinned.handle
    (show Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← Runtime.Pinned.await cb
      pure (Except.ok ()))
    (fun e => pure (Except.error e))
  row "2" 6 "cancel-await" (some (cfKind kind)) (some (cfErrorText kind))
  row "2" 7 "observe" (some (cfKind kind)) none

/-- **CM2.** A successful child whose `finally` hook increments a counter and throws, the awaited error, a
refused late cancellation, and an owner-lane sentinel that makes the post-cancellation read causal.

`cleanup` is the `hookKind` the fixture derives from its own `hookError`, not a retyped literal. The
result kinds appear only where the post-cancellation result is actually read: `await-error` records the
first result, `re-read` the post-cancel second result, and the late-cancel and sentinel rows carry
neither. `awaitError` accompanies each of those two reads with that result's exact payload. The `re-read`
row's `ordinaryCell` is the original first result and `lateCancelNoOp` the post-cancel one; the
contract's direct equality on them is what proves the refused late cancellation changed nothing. -/
private def cm2Body (pc : Runtime.PinnedConn) (fails : IO.Ref Nat) : Runtime.Pinned Unit := do
  let emit (step : Nat) (event : String) (adds : List (String × String)) : Runtime.Pinned Unit :=
    cfOwnerIO pc do
      let f ← fails.get
      IO.println (cmRecord "CM2" "1" step event (("failedFinalizerCount", toString f) :: adds))
  let hookError : IO.Error := .userError "cm: CM2 finalizer failed"
  let hookKind : String := match hookError with
    | .userError _ => "userError"
    | _ => "otherError"
  let fin : Runtime.Pinned Unit := do
    cfOwnerIO pc (fails.modify (· + 1))
    throw hookError
  let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally (Runtime.Pinned.ret ()) fin)
  emit 1 "spawn" []
  let first ← Runtime.Pinned.handle
    (show Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← Runtime.Pinned.await child
      pure (Except.ok ()))
    (fun e => pure (Except.error e))
  let firstKind := cfKind first
  emit 2 "await-error"
    [("cleanup", hookKind), ("cause", firstKind), ("awaitError", cfErrorText first),
     ("ordinaryCell", firstKind)]
  Runtime.Pinned.cancel child (IO.userError "cm: CM2 late cancellation")
  emit 3 "late-cancel" [("cleanup", hookKind)]
  let sentinel ← Runtime.Pinned.spawn (Runtime.Pinned.ret ())
  emit 4 "sentinel-spawn" [("cleanup", hookKind), ("sentinelProgress", "before")]
  let _ ← Runtime.Pinned.await sentinel
  emit 5 "sentinel-await" [("cleanup", hookKind), ("sentinelProgress", "after")]
  let second ← Runtime.Pinned.handle
    (show Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← Runtime.Pinned.await child
      pure (Except.ok ()))
    (fun e => pure (Except.error e))
  let secondKind := cfKind second
  emit 6 "re-read"
    [("cleanup", hookKind), ("cause", secondKind), ("awaitError", cfErrorText second),
     ("ordinaryCell", firstKind), ("lateCancelNoOp", secondKind), ("sentinelProgress", "after")]

/-- **CM2's direct-root completion observation.** A separate public `Async.spawnRoot` in the same invocation
settles `.completed` with its `resultReady` gated on an in-memory `Task.Join` cell: an observer registered on
the root token while the gate is held runs before the cell is written (`Join.value? = none`), and one registered
after the settlement runs immediately with the recorded outcome and sees the written value (`some`). The token is
a root token, which is what makes `Cancel.onSettled` register the observer at all; the control record carries
both registration results so a non-root token cannot make the observation vacuous. The caller releases the gate
after registering the early observer, so the ordering is decided by the in-memory cell rather than by elapsed
time. The observation is independent of CM2's pinned child, which is not a root and registers no settlement
observer. -/
private def cm2RootObservation : IO Unit := do
  let gate ← Task.Join.new (α := Unit)
  let earlySettlement ← IO.mkRef "unobserved"
  let earlyValue ← IO.mkRef "unobserved"
  let lateSettlement ← IO.mkRef "unobserved"
  let lateValue ← IO.mkRef "unobserved"
  let earlyRegistered ← IO.mkRef false
  let lateRegistered ← IO.mkRef false
  let settlementText (o : Task.Settlement) : String :=
    match o with
    | .completed => "completed"
    | .cancelled => "cancelled"
  let valueText (v : Option Unit) : String :=
    match v with
    | some _ => "some"
    | none   => "none"
  -- The gate wait as a step: registration parks the root's continuation among the cell's own waiters, and a
  -- resolution that arrives first runs it immediately under this context.
  let waitGate : Task.Async Unit :=
    ⟨fun k ctx => Task.Join.onReady gate ctx k⟩
  let program : Task.Async Unit := do
    let root ← Task.Async.spawnRoot (Task.Async.ofIO (pure ()))
      (fun _ => waitGate)
    let early ← Task.Async.ofIO (Task.Cancel.onSettled root.token (fun outcome => do
      let v ← Task.Join.value? root.cell
      earlySettlement.set (settlementText outcome)
      earlyValue.set (valueText v)))
    Task.Async.ofIO (earlyRegistered.set early.isSome)
    let push ← Task.Async.push
    Task.Async.ofIO (Task.Join.resolve gate push ())
    let _ ← Task.Async.await root
    let late ← Task.Async.ofIO (Task.Cancel.onSettled root.token (fun outcome => do
      let v ← Task.Join.value? root.cell
      lateSettlement.set (settlementText outcome)
      lateValue.set (valueText v)))
    Task.Async.ofIO (lateRegistered.set late.isSome)
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let _ ← Runtime.run e program
  let registeredText (b : Bool) : String := if b then "some" else "none"
  let earlyRegisteredText := registeredText (← earlyRegistered.get)
  let lateRegisteredText := registeredText (← lateRegistered.get)
  IO.println (s!"cm-control|case=CM2|rootRegistered={earlyRegisteredText}" ++
    s!"|earlySettlement={← earlySettlement.get}|earlyValue={← earlyValue.get}" ++
    s!"|lateRegistered={lateRegisteredText}|lateSettlement={← lateSettlement.get}" ++
    s!"|lateValue={← lateValue.get}")

/-- **CM3.** A pinned parent waits for the child's start signal, cancels the parked child through the
public route and observes its result. `cleanupCount` is the cancellation callback's own counter;
`awaitResult` and `awaitError` are emitted only on the terminal observation, from that await's actual
result kind and exact error payload. -/
private def cm3Body (pc : Runtime.PinnedConn) (cleanup : IO.Ref Nat)
    (started : IO.Ref Bool) (startResume : IO.Ref (Option CMResume)) : Runtime.Pinned Unit := do
  let emit (step : Nat) (event : String) (awaitResult : Option String)
      (awaitError : Option String) : Runtime.Pinned Unit :=
    cfOwnerIO pc do
      let c ← cleanup.get
      let additions :=
        [("cleanupCount", toString c)] ++
          (match awaitResult with
           | some kind => [("awaitResult", kind)]
           | none      => []) ++
          (match awaitError with
           | some text => [("awaitError", text)]
           | none      => [])
      IO.println (cmRecord "CM3" "1" step event additions)
  let childBody : Runtime.Pinned Unit := do
    cfSignalStart pc started startResume
    Runtime.Pinned.sleep cfFakeClock 1000
  let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally childBody
    (cfOwnerIO pc (cleanup.modify (· + 1))))
  emit 1 "spawn" none none
  cfAwaitStart pc started startResume
  emit 2 "start" none none
  Runtime.Pinned.cancel child (IO.userError "cm: CM3 child cancelled")
  emit 3 "cancel" none none
  let kind ← Runtime.Pinned.handle
    (show Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← Runtime.Pinned.await child
      pure (Except.ok ()))
    (fun e => pure (Except.error e))
  emit 4 "observe" (some (cfKind kind)) (some (cfErrorText kind))

/-- **The CM4 state**: the two in-memory gates, the claimed child's published token and start signal,
the captured pinned cleanup context, and the measured delivery, route and step counters. -/
private structure CM4Base where
  /-- The mutex the gate handshakes share. -/
  gateM : Std.BaseMutex
  /-- The condition variable the cleanup gate's releasing thread waits on. -/
  gateCv : Std.Condvar
  /-- The no-claim control's parked-finalizer resume. -/
  noClaimResume : IO.Ref (Option CMResume)
  /-- The no-claim control's waiter resume. -/
  waitResume : IO.Ref (Option CMResume)
  /-- The no-claim control's finalizer entered. -/
  noClaimEntered : IO.Ref Bool
  /-- The claimed child's cleanup finalizer entered. -/
  cleanupEntered : IO.Ref Bool
  /-- The claimed child's cell settled. -/
  cleanupSettled : IO.Ref Bool
  /-- The claimed child's parked cleanup-finalizer resume. -/
  cleanupResume : IO.Ref (Option CMResume)
  /-- The claimed child's published cancellation token. -/
  tokenRef : IO.Ref (Option Task.Cancel)
  /-- The claimed child announced its start. -/
  started : IO.Ref Bool
  /-- The claimed child's start announcement resume. -/
  startResume : IO.Ref (Option CMResume)
  /-- The claimed child's finalizer runs. -/
  fired : IO.Ref Nat
  /-- The caller's captured `Pinned.finally` cleanup context. -/
  targetCtx : IO.Ref (Option Task.Ctx)
  /-- The control child's parked finalizer context. -/
  ctlCtx : IO.Ref (Option Task.Ctx)
  /-- The control child's parked finalizer announced its start. -/
  ctlStarted : IO.Ref Bool
  /-- The control child's start announcement resume. -/
  ctlStartResume : IO.Ref (Option CMResume)
  /-- The cell the control finalizer parks on, resolved through the captured real resume. -/
  ctlCell : Task.Join Unit
  /-- The control cell's token. -/
  ctlTok : Task.Cancel
  /-- The target waiter's deliveries. -/
  deliveries : IO.Ref Nat
  /-- The cleanup result the target step stored. -/
  cleanupResult : IO.Ref (Option String)
  /-- The token the delivered continuation was resumed under. -/
  waiterToken : IO.Ref (Option String)
  /-- The context the delivered continuation ran under. -/
  waiterRoute : IO.Ref (Option String)
  /-- Calls to the target context's captured `resumeShared`. -/
  sharedResumeCalls : IO.Ref Nat
  /-- Calls to the target context's captured `resume`. -/
  ownerResumeCalls : IO.Ref Nat
  /-- Calls to the captured real `resume` that resumed the parked control finalizer body. -/
  ownerBodyResumeCalls : IO.Ref Nat
  /-- The ordinary-step detector's runs. -/
  stepRuns : IO.Ref Nat
  /-- Whether the uncancelled same-kind step ran. -/
  ordinaryStep : IO.Ref String
  /-- Whether the cancelled child's same-kind step ran. -/
  cancelledStep : IO.Ref String

/-- **The CM4 ordinary step**: one detector step, used by the uncancelled control and by the cancelled
control. It is the same callback and the same counter in both runs. -/
private def cm4StepDetector (b : CM4Base) : Task.Async Unit :=
  ⟨fun k ctx => do
    b.stepRuns.modify (· + 1)
    k () ctx⟩

/-- **CM4.** The no-claim return, then the claimed waiter's park and its single delivery.

The caller first invokes the real accessor on a live task with an ordinary finalizer parked at a gate and
no cancellation claim, and records `.ok ()` with zero deliveries before releasing that gate. It then
spawns a child whose cancellation claim is adopted, registers the target waiter from the genuine cleanup
context of its own `Pinned.finally` body with only `cancel` replaced by the child's already-cancelled
token, and waits for the child cell. Publication settles the cell through the shared inject before it
iterates the cleanup waiters, so the cell continuation is queued first; when it resumes it enqueues a
public `Runtime.spawnShared` sentinel behind the target waiter. The one-worker FIFO fires (or skips) the
target item before the sentinel resumes, and the sentinel writes the `take/publish` row from the counter
and result the target step stored. The control child's parked finalizer is resumed through the captured
real `resume`, and the ordinary-step detector runs uncancelled first and is then skipped for the cancelled
child; the same invocation emits the route and step control record. -/
private def cm4Body (pc : Runtime.PinnedConn) (e : Runtime.Executor 256) (b : CM4Base) :
    Runtime.Pinned Unit := do
  -- 1. The no-claim control: a live task whose ordinary finalizer is parked, with no cancellation claim.
  let controlFin : Runtime.Pinned Unit := do
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      Std.BaseMutex.lock b.gateM
      b.noClaimResume.set (some resume)
      b.noClaimEntered.set true
      let w? ← b.waitResume.get
      b.waitResume.set none
      Std.BaseMutex.unlock b.gateM
      match w? with
      | some w => w (.value ())
      | none => pure ())
    pure ()
  let control ← Runtime.Pinned.spawn (Runtime.Pinned.finally (Runtime.Pinned.ret ()) controlFin)
  let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    Std.BaseMutex.lock b.gateM
    if ← b.noClaimEntered.get then
      Std.BaseMutex.unlock b.gateM
      resume (.value ())
    else
      b.waitResume.set (some resume)
      Std.BaseMutex.unlock b.gateM)
  let noClaim ← Runtime.Pinned.handle
    (show Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← Runtime.Pinned.awaitShared
        (Runtime.Shared.ofEAsync (Runtime.PinnedTask.awaitCleanup control))
      pure (.ok ()))
    (fun err => pure (.error err))
  let noClaimText := match noClaim with
    | .ok () => ".ok ()"
    | .error _ => ".error"
  cfOwnerIO pc do
    let d ← b.deliveries.get
    IO.println (cmRecord "CM4" cmNa 1 "no-claim-return"
      [("noCancelAwaitCleanup", noClaimText), ("waiterDeliveries", toString d)])
  cfOwnerIO pc do
    Std.BaseMutex.lock b.gateM
    let hook? ← b.noClaimResume.get
    b.noClaimResume.set none
    Std.BaseMutex.unlock b.gateM
    match hook? with
    | some resume => resume (.value ())
    | none => pure ()
  let _ ← Runtime.Pinned.await control

  -- 2. Capture the caller's own `Pinned.finally` cleanup context.
  let grabCtx : Task.EAsync IO.Error Task.Ctx := ⟨fun k ctx => k (.ok ctx) ctx⟩
  let captureTarget : Runtime.Pinned Unit := do
    let ctx ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync grabCtx)
    cfOwnerIO pc (b.targetCtx.set (some ctx))
  let _ ← Runtime.Pinned.finally (Runtime.Pinned.ret ()) captureTarget

  -- 3. The owner-route control: the same captured real `resume` resumes a parked finalizer-body
  --    continuation in this run, so the target waiter's zero owner-resume count is not a dead counter.
  let ctlAwait : Task.EAsync IO.Error Unit :=
    ⟨fun k ctx =>
      (Task.Async.await (show Task.Task Unit from ⟨b.ctlCell, b.ctlTok⟩)).step
        (fun v ctx' => k (.ok v) ctx') ctx⟩
  let ctlFin : Runtime.Pinned Unit := do
    let ctx ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync grabCtx)
    cfOwnerIO pc (b.ctlCtx.set (some ctx))
    cfSignalStart pc b.ctlStarted b.ctlStartResume
    let _ ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync ctlAwait)
    pure ()
  let ctl ← Runtime.Pinned.spawn (Runtime.Pinned.finally (Runtime.Pinned.ret ()) ctlFin)
  cfAwaitStart pc b.ctlStarted b.ctlStartResume
  let ctlCtx? ← cfOwnerIO pc (b.ctlCtx.get)
  match ctlCtx? with
  | none => throw (.userError "cm: CM4 the control finalizer body did not publish its context")
  | some ctlCtx =>
    let resumeThroughOwner : Task.Item → BaseIO Unit := fun it => do
      b.ownerBodyResumeCalls.modify (· + 1)
      ctlCtx.resume it
    let resolveAsync : Task.Async Unit :=
      ⟨fun k ctx => do
        Task.Join.resolveFirst b.ctlCell ctx.resume ()
        k () ctx⟩
    let _ ← cfOwnerIO pc (resolveAsync.step (fun _ _ => pure ())
      { ctlCtx with resume := resumeThroughOwner })
    let _ ← Runtime.Pinned.await ctl

  -- 4. The ordinary-step control: one uncancelled same-kind item runs, then the cancelled child's item
  --    is skipped. Both use the same detector and counter.
  let beforeStep ← cfOwnerIO pc (b.stepRuns.get)
  let stepControl ← cfOwnerIO pc (Runtime.spawnShared e (cm4StepDetector b))
  let stepAwait : Task.EAsync IO.Error Unit :=
    ⟨fun k ctx => (Task.Async.await stepControl).step (fun v ctx' => k (.ok v) ctx') ctx⟩
  let _ ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync stepAwait)
  let afterStep ← cfOwnerIO pc (b.stepRuns.get)
  cfOwnerIO pc (b.ordinaryStep.set (if afterStep == beforeStep + 1 then "ran" else "notRun"))
  let cancelledControl ← cfOwnerIO pc (Runtime.spawnShared e (cm4StepDetector b))
  let stepBeforeCancel ← cfOwnerIO pc (b.stepRuns.get)
  cfOwnerIO pc (Task.Task.cancel cancelledControl (Runtime.sharedPush e) ())

  -- 5. The claimed child: it publishes its own token, then parks on a clock that never fires.
  let claimedBody : Runtime.Pinned Unit := do
    let tok ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
      (show Task.EAsync IO.Error Task.Cancel from ⟨fun k ctx => k (.ok ctx.cancel) ctx⟩))
    cfOwnerIO pc (b.tokenRef.set (some tok))
    cfSignalStart pc b.started b.startResume
    Runtime.Pinned.sleep cfFakeClock 1000
  let cleanupFin : Runtime.Pinned Unit := do
    cfOwnerIO pc (b.fired.modify (· + 1))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
      cfGateEnter b.gateM b.gateCv b.cleanupEntered b.cleanupResume resume)
    pure ()
  let child ← Runtime.Pinned.spawn (Runtime.Pinned.finally claimedBody cleanupFin)
  cfAwaitStart pc b.started b.startResume
  let tok? ← cfOwnerIO pc (b.tokenRef.get)
  match tok? with
  | none => throw (.userError "cm: CM4 the child did not publish its cancellation token")
  | some tok =>
    let tokenText := toString (Task.Cancel.id tok)
    let targetCtx? ← cfOwnerIO pc (b.targetCtx.get)
    match targetCtx? with
    | none => throw (.userError "cm: CM4 the pinned cleanup context was not captured")
    | some captured =>
      let targetCtx : Task.Ctx :=
        { captured with
          cancel := tok
          resume := fun it => do
            b.ownerResumeCalls.modify (· + 1)
            captured.resume it
          resumeShared := fun it => do
            b.sharedResumeCalls.modify (· + 1)
            captured.resumeShared it }
      let observer : IO Unit := do
        IO.println (cmRecord "CM4" tokenText 2 "claim"
          [("waiterDeliveries", toString (← b.deliveries.get))])
        (Runtime.PinnedTask.awaitCleanup child).step (fun r ctx' => do
            b.deliveries.modify (· + 1)
            b.cleanupResult.set (some (match r with
              | .ok () => "ok"
              | .error (.userError _) => "userError"
              | .error _ => "otherError"))
            b.waiterToken.set (some (toString (Task.Cancel.id ctx'.cancel)))
            b.waiterRoute.set (some (cm4CtxLabel ctx')))
          targetCtx
        IO.println (cmRecord "CM4" cmNa 3 "waiter-park"
          [("routeTableContext", cm4CtxLabel targetCtx),
           ("waiterDeliveries", toString (← b.deliveries.get))])
      let gateWaiter ← cfOwnerIO pc (IO.asTask
        (cfGateRelease b.gateM b.gateCv b.cleanupEntered b.cleanupSettled b.cleanupResume)
        _root_.Task.Priority.dedicated)
      let _ ← cfOwnerIO pc (Runtime.Leaf.watchCancel tok observer)
      Runtime.Pinned.cancel child (IO.userError "cm: CM4 child cancelled")
      let _ ← Runtime.Pinned.handle (show Runtime.Pinned Unit from Runtime.Pinned.await child)
        (fun _ => pure ())
      cfOwnerIO pc (cfGateSettle b.gateM b.gateCv b.cleanupSettled)
      let _ ← cfOwnerIO pc (IO.wait gateWaiter)

      -- 6. The sentinel: queued from the child-cell continuation behind the target waiter. The
      --    one-worker FIFO fires or skips the target before the sentinel resumes, so this row's
      --    readings are the post-drain observations.
      let sentinel : Task.Async Unit :=
        ⟨fun k ctx => do
          let d ← b.deliveries.get
          let cleanupText ← match ← b.cleanupResult.get with
            | some s => pure s
            | none => pure cmNa
          let waiterTokenText ← match ← b.waiterToken.get with
            | some s => pure s
            | none => pure cmNa
          let routeText ← match ← b.waiterRoute.get with
            | some s => pure s
            | none => pure cmNa
          IO.println (cmRecord "CM4" cmNa 4 "take/publish"
            [("waiterDeliveries", toString d), ("waiterToken", waiterTokenText),
             ("routeTableContext", routeText), ("cleanup", cleanupText)])
          k () ctx⟩
      let sentinelTask ← cfOwnerIO pc (Runtime.spawnShared e sentinel)
      let sentinelAwait : Task.EAsync IO.Error Unit :=
        ⟨fun k ctx => (Task.Async.await sentinelTask).step (fun v ctx' => k (.ok v) ctx') ctx⟩
      let _ ← Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync sentinelAwait)
      -- The cancelled ordinary-step item was enqueued ahead of the sentinel on the same FIFO, so a
      -- resumed sentinel means the one-worker executor already reached its skip.
      let stepNow ← cfOwnerIO pc (b.stepRuns.get)
      cfOwnerIO pc (b.cancelledStep.set (if stepNow == stepBeforeCancel then "skipped" else "ran"))
      let shared ← cfOwnerIO pc (b.sharedResumeCalls.get)
      let owner ← cfOwnerIO pc (b.ownerResumeCalls.get)
      let body ← cfOwnerIO pc (b.ownerBodyResumeCalls.get)
      let ordinary ← cfOwnerIO pc (b.ordinaryStep.get)
      let skipped ← cfOwnerIO pc (b.cancelledStep.get)
      cfOwnerIO pc (IO.println
        (s!"cm-control|case=CM4|sharedResumeCalls={shared}|ownerResumeCalls={owner}" ++
         s!"|ownerBodyResumeCalls={body}|ordinaryStepControl={ordinary}|cancelledStep={skipped}"))

/-- Run one cancellation-model record on one pinned connection. -/
private def cancelModel (args : List String) : IO UInt32 := do
  let scenario := args.head?.getD "CM1"
  if scenario != "CM1" && scenario != "CM2" && scenario != "CM3" && scenario != "CM4" then
    IO.eprintln "controls --cancel-model takes CM1, CM2, CM3 or CM4"
    return 2
  let addrCell ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let announced ← IO.mkRef false
  let announceM ← Std.BaseMutex.new
  let announceCv ← Std.Condvar.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    Std.BaseMutex.lock announceM
    addrCell.set (some addr)
    announced.set true
    Std.Condvar.notifyAll announceCv
    Std.BaseMutex.unlock announceM
  let normal ← IO.mkRef (0 : Nat)
  let cancelled ← IO.mkRef (0 : Nat)
  let fails ← IO.mkRef (0 : Nat)
  let cleanup ← IO.mkRef (0 : Nat)
  let started ← IO.mkRef false
  let startResume ← IO.mkRef (none : Option CMResume)
  let c4gateM ← Std.BaseMutex.new
  let c4gateCv ← Std.Condvar.new
  let c4noClaimResume ← IO.mkRef (none : Option CMResume)
  let c4waitResume ← IO.mkRef (none : Option CMResume)
  let c4noClaimEntered ← IO.mkRef false
  let c4cleanupEntered ← IO.mkRef false
  let c4cleanupSettled ← IO.mkRef false
  let c4cleanupResume ← IO.mkRef (none : Option CMResume)
  let c4token ← IO.mkRef (none : Option Task.Cancel)
  let c4started ← IO.mkRef false
  let c4startResume ← IO.mkRef (none : Option CMResume)
  let c4fired ← IO.mkRef (0 : Nat)
  let c4targetCtx ← IO.mkRef (none : Option Task.Ctx)
  let c4ctlCtx ← IO.mkRef (none : Option Task.Ctx)
  let c4ctlStarted ← IO.mkRef false
  let c4ctlStartResume ← IO.mkRef (none : Option CMResume)
  let c4ctlCell ← (Task.Join.new : IO (Task.Join Unit))
  let c4ctlTok ← Task.Cancel.new
  let c4deliveries ← IO.mkRef (0 : Nat)
  let c4cleanupResult ← IO.mkRef (none : Option String)
  let c4waiterToken ← IO.mkRef (none : Option String)
  let c4waiterRoute ← IO.mkRef (none : Option String)
  let c4shared ← IO.mkRef (0 : Nat)
  let c4owner ← IO.mkRef (0 : Nat)
  let c4ownerBody ← IO.mkRef (0 : Nat)
  let c4stepRuns ← IO.mkRef (0 : Nat)
  let c4ordinaryStep ← IO.mkRef ""
  let c4cancelledStep ← IO.mkRef ""
  let c4 : CM4Base :=
    { gateM := c4gateM
      gateCv := c4gateCv
      noClaimResume := c4noClaimResume
      waitResume := c4waitResume
      noClaimEntered := c4noClaimEntered
      cleanupEntered := c4cleanupEntered
      cleanupSettled := c4cleanupSettled
      cleanupResume := c4cleanupResume
      tokenRef := c4token
      started := c4started
      startResume := c4startResume
      fired := c4fired
      targetCtx := c4targetCtx
      ctlCtx := c4ctlCtx
      ctlStarted := c4ctlStarted
      ctlStartResume := c4ctlStartResume
      ctlCell := c4ctlCell
      ctlTok := c4ctlTok
      deliveries := c4deliveries
      cleanupResult := c4cleanupResult
      waiterToken := c4waiterToken
      waiterRoute := c4waiterRoute
      sharedResumeCalls := c4shared
      ownerResumeCalls := c4owner
      ownerBodyResumeCalls := c4ownerBody
      stepRuns := c4stepRuns
      ordinaryStep := c4ordinaryStep
      cancelledStep := c4cancelledStep }
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc =>
    if scenario == "CM1" then cm1Body pc normal cancelled started startResume
    else if scenario == "CM2" then cm2Body pc fails
    else if scenario == "CM3" then cm3Body pc cleanup started startResume
    else cm4Body pc e c4
  let hooks ← Runtime.Hooks.new
  let server ← IO.asTask (do
    let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true
      announce body
    match outcome with
    | .ok () => pure ()
    | .error err => IO.println s!"cm|case={scenario}|server=failed|message={toString err}")
    _root_.Task.Priority.dedicated
  Std.BaseMutex.lock announceM
  Std.Condvar.waitUntil announceCv announceM (do return (← announced.get))
  Std.BaseMutex.unlock announceM
  match ← addrCell.get with
  | none =>
    IO.println s!"cm|case={scenario}|setup=no-address"
    return 2
  | some addr =>
    let client ← IO.asTask (do
      Std.Async.Async.block do
        let c ← Std.Async.TCP.Socket.Client.mk
        c.connect addr
        c.shutdown) _root_.Task.Priority.dedicated
    let _ ← IO.wait server
    let _ ← IO.wait client
    if scenario == "CM2" then
      cm2RootObservation
    return 0

/-- Join one dedicated control task, rethrowing its own error with the control's name. -/
private def joinControl {α : Type} (what : String) (t : Task (Except IO.Error α)) : IO α := do
  match ← IO.wait t with
  | .ok v => return v
  | .error err => throw (IO.userError s!"{what}: the dedicated task failed with {err}")

/-- **Direct atomic readiness publication.**

`LeanIn.Runtime.AtomicUInt64` is the single-cell primitive the pinned lanes publish a readiness bit
through: a release store while the lane lock is held, and an acquire load by the park. This control
drives that primitive alone, with no executor, over one fresh cell created at 0, and pairs it with the
ordinary non-atomic payload the bit is there to announce: a shared `IO.Ref` that the atomic word is the
only ordering for. A dedicated reader and a dedicated writer take turns:

1. the reader acquire-loads the fresh cell and observes the initial 0, then resolves the gate the
   writer waits on;
2. the writer resolves the gate the reader waits on, writes the ordinary payload, and release-stores 1;
3. the reader acquire-loads until it observes 1, and only then reads the payload;
4. the reader acknowledges with a gate the writer waits on;
5. the writer release-stores 0 and resolves the reader's last gate;
6. the reader acquire-loads and observes the cleared 0.

The payload is a separate reading of its own: the writer's ordinary store is sequenced before the
release store, the reader's ordinary load is sequenced after an acquire load that observed that store,
and those two atomic operations are the *only* ordering between them. The wake gate is resolved before
the payload write and the acknowledgement after the payload read, so no gate carries the payload to the
reader. The reader learns the payload is ready from the word itself, by acquire-loading it, which is why
`published` stays 0 (rather than the payload being read anyway) when the release store never lands.

Both the nonzero and the zero reading come from the same cell in the same run, so a reader that returns
a constant, and a writer whose store never lands, each fail a different reading. The gates are stock
`IO.Promise`s: they decide *when* an operation runs and carry no value, so the only source of the value
the reader reports is the atomic cell. No network, no clock, no sleep, and no `fetchAddRelaxed`
participates. The orders are N1570 7.17.3's release store and acquire load; see
`LeanIn/Runtime/AtomicUInt64.lean` and `c/netuv.c`.

The mode prints what it observed and exits 0 even when the observation is wrong: the assertion lives in
`tests/pinned-readiness-publication.sh`, so a wrong value is the scenario's red rather than an
invocation error. -/
def pinnedReadinessPublication : IO UInt32 := do
  let cell ← Runtime.AtomicUInt64.new 0
  let sentinel : UInt64 := 1
  -- The ordinary payload, deliberately not atomic and not passed through any gate: the follower may
  -- read it only because its acquire load observed the release store of `sentinel`, and the two are
  -- the whole of the ordering between the write and this read.
  let payload : UInt64 := 0x5A17C0DE
  let publishedPayload ← IO.mkRef (0 : UInt64)
  -- One gate per direction. `initialRead` orders the reader's first load before everything the writer
  -- does, so the initial absence is observed before the payload exists; `wake` only tells the reader
  -- to start acquire-loading and is resolved *before* the payload write, so it carries nothing;
  -- `oneObserved` is the ack that lets the writer clear the cell and is resolved after the payload
  -- read; `cleared` orders the clearing store before the last load.
  let initialRead ← IO.Promise.new (α := Unit)
  let wake ← IO.Promise.new (α := Unit)
  let oneObserved ← IO.Promise.new (α := Unit)
  let cleared ← IO.Promise.new (α := Unit)
  -- A bound only so that a release store that never lands is reported as an observed 0 (the fixture's
  -- assertion failure) instead of hanging into the watchdog. A store that lands is observed within a
  -- handful of loads; the number is not a timing assumption and no clock is read.
  let spinBudget : Nat := 2 ^ 30
  let reader ← IO.asTask (do
      let initial ← Runtime.AtomicUInt64.loadAcquire cell
      initialRead.resolve ()
      let _ ← IO.wait (wake.result?)
      let mut one ← Runtime.AtomicUInt64.loadAcquire cell
      let mut spins : Nat := 0
      while one != sentinel && spins < spinBudget do
        spins := spins + 1
        one ← Runtime.AtomicUInt64.loadAcquire cell
      -- Read only after an acquire load has observed the release-stored sentinel: nothing else the
      -- reader has done orders the writer's payload write before this load.
      let seen ← if one == sentinel then publishedPayload.get else pure 0
      oneObserved.resolve ()
      let _ ← IO.wait (cleared.result?)
      let zero ← Runtime.AtomicUInt64.loadAcquire cell
      return (initial, one, zero, seen)) _root_.Task.Priority.dedicated
  let writer ← IO.asTask (do
      let _ ← IO.wait (initialRead.result?)
      wake.resolve ()
      publishedPayload.set payload
      let _ ← Runtime.AtomicUInt64.storeRelease cell sentinel
      let _ ← IO.wait (oneObserved.result?)
      let _ ← Runtime.AtomicUInt64.storeRelease cell 0
      cleared.resolve ()) _root_.Task.Priority.dedicated
  let _ ← joinControl "pinned readiness publication writer" writer
  let (initial, one, zero, seen) ← joinControl "pinned readiness publication reader" reader
  IO.println s!"atomicu64|phase=publication|initial={initial}|published={one}|cleared={zero}|sentinel={sentinel}|payload_expected={payload}|payload_observed={seen}"
  return 0

/-- **The absence control for the publication read.**

The same cell construction and the same cross-thread acquire load, with no publisher and no gate: a
dedicated reader must observe the initial 0. Without it, the publication control's sentinel reading
could not be attributed to the store, and a read that always returned a fixed constant would not be
caught. The mode prints its observation and exits 0; the fixture asserts. -/
def pinnedReadinessAbsent : IO UInt32 := do
  let cell ← Runtime.AtomicUInt64.new 0
  let reader ← IO.asTask (do
      return (← Runtime.AtomicUInt64.loadAcquire cell)) _root_.Task.Priority.dedicated
  let observed ← joinControl "pinned readiness absence reader" reader
  IO.println s!"atomicu64|phase=absence|initial=0|observed={observed}|zero={observed == 0}|publisher=none"
  return 0

/-- **The fetch-add word's prior value.**

Pins `fetchAddRelaxed`'s prior-value return and its monotonic order on one cell: a cell created at 10,
incremented by 1 three times, must return 10, 11 and 12, and a final acquire load must read 13. This is
the sequential use a carrier makes of the word; the concurrent no-lost-update argument across carriers
is A4's control, not this one. The mode prints what it observed and exits 0; the fixture asserts. -/
def atomicU64FetchAdd : IO UInt32 := do
  let cell ← Runtime.AtomicUInt64.new 10
  let prior1 ← Runtime.AtomicUInt64.fetchAddRelaxed cell 1
  let prior2 ← Runtime.AtomicUInt64.fetchAddRelaxed cell 1
  let prior3 ← Runtime.AtomicUInt64.fetchAddRelaxed cell 1
  let after ← Runtime.AtomicUInt64.loadAcquire cell
  IO.println s!"atomicu64|phase=fetchAdd|initial=10|prior1={prior1}|prior2={prior2}|prior3={prior3}|after={after}"
  return 0

/-- A member result as a stable label: a success carries its value, a failure its message, so a scenario can
show which member a join returned and that a member's own error survived the join. -/
private def joinSetLabel (r : Except IO.Error Nat) : String :=
  match r with
  | .ok n    => s!"ok:{n}"
  | .error e => s!"err:{e}"

/-- The same label for a poll result, with "nothing ready" spelled out. -/
private def joinSetLabelOpt (r : Option (Except IO.Error Nat)) : String :=
  match r with
  | none   => "none"
  | some v => joinSetLabel v

/-- A poll result that names the option's presence too: `some:<member label>` or `none`. -/
private def joinSetLabelSome (r : Option (Except IO.Error Nat)) : String :=
  match r with
  | none   => "none"
  | some v => s!"some:{joinSetLabel v}"

/-- A join result as `ok`/`error`, for the scenarios that name no values. -/
private def joinSetOutcome (r : Except IO.Error Nat) : String :=
  match r with
  | .ok _    => "ok"
  | .error _ => "error"

/-- The outcomes of a joined list, comma-separated. -/
private def joinSetOutcomes (rs : List (Except IO.Error Nat)) : String :=
  String.intercalate "," (rs.map joinSetOutcome)

/-- A poll result as `ok`/`error`, with a handle that has not settled spelled `none`. -/
private def joinSetOutcomeOpt (r : Option (Except IO.Error Nat)) : String :=
  match r with
  | none   => "none"
  | some v => joinSetOutcome v

/-- **JS1.** Controlled sequential release: with one member settled at each call, the pre-release probe reports
nothing and then every member is joined exactly once, the failing member's error intact and a sibling still
returning its own success. Each released member is settled before its join by publicly awaiting the handle the
spawn returned, so no join depends on elapsed time or on a member that is merely ready-but-unsettled; nothing
here reads an order among members that are ready together. A fresh empty set is then polled, waited on, listed,
aborted while it is still open, and shut down, and those observations are recorded too: nothing is ever reported
and both actions return. A separate fresh one-member set, gated and settled the same way, reports its member's
value on the first poll and nothing on the second — a settled member is consumed by the poll that returns it —
and is then shut down. A second fresh one-member set, settled the same way, shows `joinAll` reporting that
member's value, so the empty list is a property of the empty set rather than of `joinAll`. -/
private def joinSetJ1 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let set ← LeanIn.Task.JoinSet.new (α := Nat)
  let g0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let settledGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let settledStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let nonEmptyGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let nonEmptyStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let member (gate : IO.Promise (Except IO.Error Unit)) (r : Except IO.Error Nat) :
        LeanIn.Task.EAsync IO.Error Nat := do
      let _ ← Runtime.Leaf.awaitPromiseE hooks gate
      match r with
      | .ok v => return v
      | .error e => throw e
    let h0 ← LeanIn.Task.JoinSet.spawn set (member g0 (.ok 10))
    let h1 ← LeanIn.Task.JoinSet.spawn set (member g1 (.error (.userError "member-1")))
    let h2 ← LeanIn.Task.JoinSet.spawn set (member g2 (.ok 30))
    let before ← monadLift (LeanIn.Task.JoinSet.tryJoinNext set)
    monadLift (IO.Promise.resolve (.ok ()) g0 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h0)
    let first ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
    monadLift (IO.Promise.resolve (.ok ()) g1 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h1)
    let second ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
    monadLift (IO.Promise.resolve (.ok ()) g2 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
    let third ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
    let rest ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
    -- A fresh empty set: polling, waiting and listing report nothing; abortAll is called while the set is still
    -- open, then shutdown closes it, and both return.
    let emptySet ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let emptyTry ← monadLift (LeanIn.Task.JoinSet.tryJoinNext emptySet)
    let emptyJoin ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext emptySet)
    let emptyAll ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinAll emptySet)
    monadLift (LeanIn.Task.JoinSet.abortAll emptySet)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown emptySet)
    let emptyAllLabel := if emptyAll.isEmpty then "[]" else joinSetOutcomes emptyAll
    -- A separate fresh one-member set: the member announces that it started and then parks on its own gate.
    -- Releasing that gate and publicly awaiting the saved handle settle it, so the first poll consumes the
    -- settled member and the second reports nothing.
    let settledSet ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let settledMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (IO.Promise.resolve (.ok ()) settledStarted : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks settledGate
      return 40
    let settledHandle ← LeanIn.Task.JoinSet.spawn settledSet settledMember
    let _ ← Runtime.Leaf.awaitPromiseE hooks settledStarted
    monadLift (IO.Promise.resolve (.ok ()) settledGate : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await settledHandle)
    let trySettled ← monadLift (LeanIn.Task.JoinSet.tryJoinNext settledSet)
    let tryAfterSettled ← monadLift (LeanIn.Task.JoinSet.tryJoinNext settledSet)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown settledSet)
    -- A second fresh one-member set, settled the same way: `joinAll` on a non-empty set reports that member's
    -- value, so the empty list above is a property of the empty set rather than of `joinAll`.
    let nonEmptySet ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let nonEmptyMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (IO.Promise.resolve (.ok ()) nonEmptyStarted : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks nonEmptyGate
      return 41
    let nonEmptyHandle ← LeanIn.Task.JoinSet.spawn nonEmptySet nonEmptyMember
    let _ ← Runtime.Leaf.awaitPromiseE hooks nonEmptyStarted
    monadLift (IO.Promise.resolve (.ok ()) nonEmptyGate : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await nonEmptyHandle)
    let nonEmptyAll ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinAll nonEmptySet)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown nonEmptySet)
    let nonEmptyAllLabel := String.intercalate "," (nonEmptyAll.map joinSetLabel)
    line.set s!"record:joinset|case=JS1|members=3|before={joinSetLabelOpt before}|first={joinSetLabelOpt first}|second={joinSetLabelOpt second}|third={joinSetLabelOpt third}|rest={joinSetLabelOpt rest}|emptyTry={joinSetLabelOpt emptyTry}|emptyJoin={joinSetLabelOpt emptyJoin}|emptyAll={emptyAllLabel}|nonEmptyAll={nonEmptyAllLabel}|emptyShutdown=yes|emptyAbort=ok|trySettled={joinSetLabelSome trySettled}|tryAfterSettled={joinSetLabelSome tryAfterSettled}"
  match ← Runtime.run e program with
  | .error err => IO.println s!"joinset|case=JS1|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0

/-- A stage marker on stdout, flushed as it is written: a driver that kills a stalled run still holds the last
stage the scenario reached in its captured output. A marker records progress and is never an assertion. -/
private def joinSetStage (scenario name : String) : IO Unit := do
  IO.println s!"joinset|case={scenario}|stage={name}"
  (← IO.getStdout).flush

/-- **JS2.** `Scope.onExit` requests cancellation of a parked set. The exit runs the registered `abortAll`, the
tokens are read, every gate is released unconditionally, `joinNext` is called exactly once and its result is
saved without reading it, and `shutdown` drains. The record is emitted after those observations: each saved
handle's token identity and resolved outcome, the joined member's tag and value, each member's own cleanup
count, and whether `shutdown` returned. A cancellation request that never arrived is observable rather than
fatal here, because the gates are released before `joinNext`; the record reports what happened and the
driver decides whether it matches the contract. Each boundary before the record — the gated members, the scope
exit, the flag read, the gate release, the `joinNext` return and the drain — writes a flushed `stage=` marker,
so a killed run still reports the last stage it reached. A failure of the scenario's own setup prints a partial
record carrying `setupError` and exits 2; a mismatch between the observations and the contract still prints a
normal record and exits 0. -/
private def joinSetJ2 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let scope ← Runtime.Scope.new
  let set ← LeanIn.Task.JoinSet.new (α := Nat)
  let gA ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gB ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sA ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sB ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupA ← IO.mkRef (0 : Nat)
  let cleanupB ← IO.mkRef (0 : Nat)
  let handles ← IO.mkRef ([] : List (LeanIn.Task.Task (Except IO.Error Nat)))
  let line ← IO.mkRef ""
  Runtime.Scope.onExit scope (LeanIn.Task.JoinSet.abortAll set)
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let member (id : Nat) (gate started : IO.Promise (Except IO.Error Unit))
        (cleanups : IO.Ref Nat) : LeanIn.Task.EAsync IO.Error Nat :=
      LeanIn.Task.Async.«finally»
        ((do
          monadLift (IO.Promise.resolve (.ok ()) started : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks gate
          return id) : LeanIn.Task.EAsync IO.Error Nat)
        (LeanIn.Task.Async.ofIO (cleanups.modify (· + 1)))
    let hA ← LeanIn.Task.JoinSet.spawn set (member 1 gA sA cleanupA)
    let hB ← LeanIn.Task.JoinSet.spawn set (member 2 gB sB cleanupB)
    handles.set [hA, hB]
    let _ ← Runtime.Leaf.awaitPromiseE hooks sA
    let _ ← Runtime.Leaf.awaitPromiseE hooks sB
    monadLift (joinSetStage "JS2" "gated")
    monadLift (Runtime.Scope.exit scope)
    monadLift (joinSetStage "JS2" "scopeExited")
    let hs ← handles.get
    let ids := String.intercalate "," ((hs.map (fun h => h.token.id)).map toString)
    let flags ← monadLift (hs.mapM (fun h => h.token.isSet) : IO (List Bool))
    let cancelled := String.intercalate "," (flags.map (fun b => if b then "true" else "false"))
    monadLift (joinSetStage "JS2" "flagsRead")
    -- Unconditional, before `joinNext`: a member parked on a gate must not outlive this scenario, and a
    -- cancellation that never arrived must still report a settled member rather than park the wait.
    monadLift (IO.Promise.resolve (.ok ()) gA : BaseIO Unit)
    monadLift (IO.Promise.resolve (.ok ()) gB : BaseIO Unit)
    monadLift (joinSetStage "JS2" "gatesReleased")
    let joined ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
    monadLift (joinSetStage "JS2" "joinNextTaken")
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown set)
    monadLift (joinSetStage "JS2" "drained")
    let awaited : LeanIn.Task.Async (List (Except IO.Error Nat)) :=
      hs.mapM LeanIn.Task.Async.await
    let vals ← LeanIn.Task.EAsync.ofAsync awaited
    let cleanedA ← cleanupA.get
    let cleanedB ← cleanupB.get
    let joinedTag := joinSetOutcomeOpt joined
    let joinedValue := match joined with
      | none           => "-"
      | some (.ok n)   => s!"ok:{n}"
      | some (.error e) => s!"error:{e}"
    let results := joinSetOutcomes vals
    line.set s!"record:joinset|case=JS2|members=2|handleIds={ids}|cancelled={cancelled}|joinNext={joinedTag}|joinNextValue={joinedValue}|results={results}|cleanupCounts={cleanedA},{cleanedB}|shutdown=yes"
  let runResult ← try
      some <$> Runtime.run e program
    catch err =>
      IO.println s!"joinset|case=JS2|setupError={err}"
      pure none
  match runResult with
  | none => return 2
  | some (.error err) => IO.println s!"joinset|case=JS2|setupError={err}"; return 2
  | some (.ok ()) => IO.println (← line.get); return 0

/-- **JS3.** `shutdown` alone, with parked members: each member's own cleanup count is read only after `shutdown`
returned, and every member is an error result by then. -/
private def joinSetJ3 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let set ← LeanIn.Task.JoinSet.new (α := Nat)
  let gA ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gB ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sA ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sB ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupA ← IO.mkRef (0 : Nat)
  let cleanupB ← IO.mkRef (0 : Nat)
  let handles ← IO.mkRef ([] : List (LeanIn.Task.Task (Except IO.Error Nat)))
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let member (id : Nat) (gate started : IO.Promise (Except IO.Error Unit))
        (cleanups : IO.Ref Nat) : LeanIn.Task.EAsync IO.Error Nat :=
      LeanIn.Task.Async.«finally»
        ((do
          monadLift (IO.Promise.resolve (.ok ()) started : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks gate
          return id) : LeanIn.Task.EAsync IO.Error Nat)
        (LeanIn.Task.Async.ofIO (cleanups.modify (· + 1)))
    let hA ← LeanIn.Task.JoinSet.spawn set (member 1 gA sA cleanupA)
    let hB ← LeanIn.Task.JoinSet.spawn set (member 2 gB sB cleanupB)
    handles.set [hA, hB]
    let _ ← Runtime.Leaf.awaitPromiseE hooks sA
    let _ ← Runtime.Leaf.awaitPromiseE hooks sB
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown set)
    let cleanedA ← cleanupA.get
    let cleanedB ← cleanupB.get
    let hs ← handles.get
    let vals ← LeanIn.Task.EAsync.ofAsync (hs.mapM LeanIn.Task.Async.await)
    line.set s!"record:joinset|case=JS3|members=2|cleanupCounts={cleanedA},{cleanedB}|results={joinSetOutcomes vals}|shutdown=yes"
  match ← Runtime.run e program with
  | .error err => IO.println s!"joinset|case=JS3|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0

/-- **JS4.** Members finish in reverse spawn order; `joinAll` still returns every result in spawn order, with
the middle member's failure as a value and no sibling cancelled. The reverse order is controlled by publicly
awaiting each saved handle before the next gate is released, so no clock and no scheduler detail is read. A
fresh one-member set is polled the same way first, so the trailing `none` follows a poll that does report. -/
private def joinSetJ4 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let set ← LeanIn.Task.JoinSet.new (α := Nat)
  let g0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let controlGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let controlStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let member (gate : IO.Promise (Except IO.Error Unit)) (r : Except IO.Error Nat) :
        LeanIn.Task.EAsync IO.Error Nat := do
      let _ ← Runtime.Leaf.awaitPromiseE hooks gate
      match r with
      | .ok v => return v
      | .error e => throw e
    let h0 ← LeanIn.Task.JoinSet.spawn set (member g0 (.ok 10))
    let h1 ← LeanIn.Task.JoinSet.spawn set (member g1 (.error (.userError "member-1")))
    let h2 ← LeanIn.Task.JoinSet.spawn set (member g2 (.ok 30))
    -- Positive control on a fresh one-member set: settled through its own gate and saved handle, it reports
    -- its member on the first poll, so the trailing `none` follows a poll that does report.
    let controlSet ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let controlMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (IO.Promise.resolve (.ok ()) controlStarted : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks controlGate
      return 41
    let controlHandle ← LeanIn.Task.JoinSet.spawn controlSet controlMember
    let _ ← Runtime.Leaf.awaitPromiseE hooks controlStarted
    monadLift (IO.Promise.resolve (.ok ()) controlGate : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await controlHandle)
    let tryControl ← monadLift (LeanIn.Task.JoinSet.tryJoinNext controlSet)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown controlSet)
    -- Reverse finish: each saved handle is publicly settled before the next gate is released.
    monadLift (IO.Promise.resolve (.ok ()) g2 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
    monadLift (IO.Promise.resolve (.ok ()) g1 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h1)
    monadLift (IO.Promise.resolve (.ok ()) g0 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h0)
    let rs ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinAll set)
    let remaining ← monadLift (LeanIn.Task.JoinSet.tryJoinNext set)
    line.set s!"record:joinset|case=JS4|members=3|results={String.intercalate "," (rs.map joinSetLabel)}|remaining={joinSetLabelOpt remaining}|tryControl={joinSetLabelSome tryControl}"
  match ← Runtime.run e program with
  | .error err => IO.println s!"joinset|case=JS4|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0

/-- The fail-fast recipe as a program step: loop on `joinNext`, and on the first `.error` request cancellation
of the remaining members (`abortAll`) and drain the set (`shutdown`), returning that failure. A successful member
is skipped and an empty set ends the loop with `none`. It is a caller's recipe rather than a `JoinSet` method,
because the set is policy-free — a member's failure is a value, not the set's failure. -/
private partial def joinSetFailFast (set : LeanIn.Task.JoinSet Nat) :
    LeanIn.Task.EAsync IO.Error (Option (Except IO.Error Nat)) := do
  let next ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
  match next with
  | some (.error _) => do
      monadLift (LeanIn.Task.JoinSet.abortAll set)
      let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown set)
      return next
  | some (.ok _) => joinSetFailFast set
  | none => return none

/-- **JS5.** The two recipes that drain a set, each with its own fresh members, gates and cleanup counters.

* The **fail-fast recipe** loops on `joinNext` until a member fails, then calls `abortAll` and `shutdown`. The
  saved handles and each member's own cleanup count is read after that drain and reported.
* The **finalizer recipe** is `Async.finally body (JoinSet.shutdown set)`. The body starts two gated members,
  records that both are still pending, and returns without cancelling or draining anything; the outer finalizer
  is the only drain. The saved handles and each member's own cleanup count are read and reported after the
  wrapper returns.

Both sub-cases release their still-parked gates after the readings, so no gate outlives the scenario even when
the observations do not match the contract. The record reports what happened; the driver decides whether it
matches. Every boundary in both sub-cases — the recipe's gates, release and drain, and the finalizer body's
pending observation and wrapper drain — writes a flushed `stage=` marker before the record, so a killed run
still reports the last stage it reached. A failure of the scenario's own setup prints a partial record carrying
`setupError` and exits 2, while a contract mismatch still prints a normal record and exits 0. -/
private def joinSetJ5 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let recipeSet ← LeanIn.Task.JoinSet.new (α := Nat)
  let gr0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gr1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gr2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let rs0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let rs1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let rs2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let recipeCleanup0 ← IO.mkRef (0 : Nat)
  let recipeCleanup1 ← IO.mkRef (0 : Nat)
  let recipeCleanup2 ← IO.mkRef (0 : Nat)
  let recipeHandles ← IO.mkRef ([] : List (LeanIn.Task.Task (Except IO.Error Nat)))
  let finalSet ← LeanIn.Task.JoinSet.new (α := Nat)
  let gf0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gf1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let fs0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let fs1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let finalCleanupA ← IO.mkRef (0 : Nat)
  let finalCleanupB ← IO.mkRef (0 : Nat)
  let finalHandles ← IO.mkRef ([] : List (LeanIn.Task.Task (Except IO.Error Nat)))
  let finalPending ← IO.mkRef false
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let member (gate started : IO.Promise (Except IO.Error Unit)) (cleanups : IO.Ref Nat)
        (r : Except IO.Error Nat) : LeanIn.Task.EAsync IO.Error Nat :=
      LeanIn.Task.Async.«finally»
        ((do
          monadLift (IO.Promise.resolve (.ok ()) started : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks gate
          match r with
          | .ok v => return v
          | .error e => throw e) : LeanIn.Task.EAsync IO.Error Nat)
        (LeanIn.Task.Async.ofIO (cleanups.modify (· + 1)))
    -- The fail-fast recipe, with no outer finalizer: the recipe itself is the drain.
    let h0 ← LeanIn.Task.JoinSet.spawn recipeSet
      (member gr0 rs0 recipeCleanup0 (.error (.userError "member-0")))
    let h1 ← LeanIn.Task.JoinSet.spawn recipeSet
      (member gr1 rs1 recipeCleanup1 (.ok 1))
    let h2 ← LeanIn.Task.JoinSet.spawn recipeSet
      (member gr2 rs2 recipeCleanup2 (.ok 2))
    recipeHandles.set [h0, h1, h2]
    let _ ← Runtime.Leaf.awaitPromiseE hooks rs0
    let _ ← Runtime.Leaf.awaitPromiseE hooks rs1
    let _ ← Runtime.Leaf.awaitPromiseE hooks rs2
    monadLift (joinSetStage "JS5" "recipeGated")
    monadLift (IO.Promise.resolve (.ok ()) gr0 : BaseIO Unit)
    monadLift (joinSetStage "JS5" "recipeReleased")
    let firstFailure ← joinSetFailFast recipeSet
    let recipeCleaned0 ← recipeCleanup0.get
    let recipeCleaned1 ← recipeCleanup1.get
    let recipeCleaned2 ← recipeCleanup2.get
    monadLift (joinSetStage "JS5" "recipeDrained")
    let recipeVals ← LeanIn.Task.EAsync.ofAsync
      ((← recipeHandles.get).mapM LeanIn.Task.Async.await)
    -- Hygiene: the recipe never released these two gates.
    monadLift (IO.Promise.resolve (.ok ()) gr1 : BaseIO Unit)
    monadLift (IO.Promise.resolve (.ok ()) gr2 : BaseIO Unit)
    let firstLabel := joinSetOutcomeOpt firstFailure
    let recipeResults := String.intercalate "," (recipeVals.map joinSetOutcome)
    monadLift (joinSetStage "JS5" "recipeRead")
    -- The finalizer recipe: this body starts gated members and returns while they are still pending, with no
    -- abortAll or shutdown of its own. The wrapper below is the only drain.
    let finalBody : LeanIn.Task.EAsync IO.Error Unit := do
      let f0 ← LeanIn.Task.JoinSet.spawn finalSet
        (member gf0 fs0 finalCleanupA (.ok 5))
      let f1 ← LeanIn.Task.JoinSet.spawn finalSet
        (member gf1 fs1 finalCleanupB (.ok 6))
      finalHandles.set [f0, f1]
      let _ ← Runtime.Leaf.awaitPromiseE hooks fs0
      let _ ← Runtime.Leaf.awaitPromiseE hooks fs1
      monadLift (joinSetStage "JS5" "finalGated")
      -- A public reading of "both still pending": a member's cell settles only after its counted finalizer, and
      -- the gates are unresolved, so both counts untouched means neither member has settled yet.
      let pendingA ← finalCleanupA.get
      let pendingB ← finalCleanupB.get
      finalPending.set (pendingA + pendingB == 0)
      monadLift (joinSetStage "JS5" "finalPending")
    let wrapped := LeanIn.Task.Async.«finally» finalBody (LeanIn.Task.JoinSet.shutdown finalSet)
    let _ ← wrapped
    let finalCleanedA ← finalCleanupA.get
    let finalCleanedB ← finalCleanupB.get
    monadLift (joinSetStage "JS5" "finalDrained")
    let finalVals ← LeanIn.Task.EAsync.ofAsync
      ((← finalHandles.get).mapM LeanIn.Task.Async.await)
    let bodyPending ← finalPending.get
    -- Hygiene: only the outer finalizer was allowed to settle these members; the parked gates go now.
    monadLift (IO.Promise.resolve (.ok ()) gf0 : BaseIO Unit)
    monadLift (IO.Promise.resolve (.ok ()) gf1 : BaseIO Unit)
    let finalResults := String.intercalate "," (finalVals.map joinSetOutcome)
    monadLift (joinSetStage "JS5" "finalRead")
    line.set s!"record:joinset|case=JS5|recipeMembers=3|recipeFirst={firstLabel}|recipeFailFast=abortAll+shutdown|recipeResults={recipeResults}|recipeCleanupCounts={recipeCleaned0},{recipeCleaned1},{recipeCleaned2}|finallyMembers=2|finallyBodyPending={bodyPending}|finallyResults={finalResults}|finallyCleanupCounts={finalCleanedA},{finalCleanedB}"
  let runResult ← try
      some <$> Runtime.run e program
    catch err =>
      IO.println s!"joinset|case=JS5|setupError={err}"
      pure none
  match runResult with
  | none => return 2
  | some (.error err) => IO.println s!"joinset|case=JS5|setupError={err}"; return 2
  | some (.ok ()) => IO.println (← line.get); return 0

/-- **JS6.** A closed set stays closed. A gated member is spawned into a fresh set, and `shutdown` closes the
set, cancels that member and drains it before returning; the cleanup count is read after that return and the
saved handle is awaited publicly there, its `.error` recorded. A `spawn` after the close returns a typed
`IO.Error` failure in its `Except` channel before starting anything; a concurrent close that wins the
registration race instead cancels the parked wrapper without awaiting it, and no member body runs either way.
Before the close, three fresh one-member sets, each settled through its own gate and saved handle and shut
down after its read, show `tryJoinNext`, `joinNext` and `joinAll` reporting a member on an open set, so the
closed set's later `none` and empty list follow observations that do report. The closed set is then polled,
waited on and listed, and a second `shutdown` returns; the record is emitted after all of those observations.
The scenario is sequential: it asserts nothing about a concurrent interleaving of `spawn` and `shutdown`,
only the state the total order leaves behind. -/
private def joinSetJ6 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let set ← LeanIn.Task.JoinSet.new (α := Nat)
  let gate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let started ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let tryControlGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let tryStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let joinControlGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let joinStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let allControlGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let allStarted ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanups ← IO.mkRef (0 : Nat)
  let closedBodyRan ← IO.mkRef false
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    -- Pre-close positives on fresh one-member sets: each poll and the list report a settled member, so the
    -- closed set's later `none` and empty list follow observations that do report. Each control set is shut
    -- down after its read and is never reused.
    let trySet ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let tryMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (IO.Promise.resolve (.ok ()) tryStarted : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks tryControlGate
      return 41
    let tryHandle ← LeanIn.Task.JoinSet.spawn trySet tryMember
    let _ ← Runtime.Leaf.awaitPromiseE hooks tryStarted
    monadLift (IO.Promise.resolve (.ok ()) tryControlGate : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await tryHandle)
    let tryControl ← monadLift (LeanIn.Task.JoinSet.tryJoinNext trySet)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown trySet)
    let joinSetC ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let joinMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (IO.Promise.resolve (.ok ()) joinStarted : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks joinControlGate
      return 42
    let joinHandle ← LeanIn.Task.JoinSet.spawn joinSetC joinMember
    let _ ← Runtime.Leaf.awaitPromiseE hooks joinStarted
    monadLift (IO.Promise.resolve (.ok ()) joinControlGate : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await joinHandle)
    let joinControl ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext joinSetC)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown joinSetC)
    let allSetC ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let allMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (IO.Promise.resolve (.ok ()) allStarted : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromiseE hooks allControlGate
      return 43
    let allHandle ← LeanIn.Task.JoinSet.spawn allSetC allMember
    let _ ← Runtime.Leaf.awaitPromiseE hooks allStarted
    monadLift (IO.Promise.resolve (.ok ()) allControlGate : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await allHandle)
    let allControl ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinAll allSetC)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown allSetC)
    let allControlLabel := String.intercalate "," (allControl.map joinSetLabel)
    -- Affirmative control for the marker the refused spawn below is expected not to set: a member that does
    -- run records itself, so the later `false` follows a marker that reports when it is set.
    let probeSet ← monadLift (LeanIn.Task.JoinSet.new (α := Nat))
    let probeMember : LeanIn.Task.EAsync IO.Error Nat := do
      monadLift (closedBodyRan.set true : BaseIO Unit)
      return 44
    let probeHandle ← LeanIn.Task.JoinSet.spawn probeSet probeMember
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await probeHandle)
    let openBodyRan ← closedBodyRan.get
    monadLift (closedBodyRan.set false : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown probeSet)
    let member : LeanIn.Task.EAsync IO.Error Nat :=
      LeanIn.Task.Async.«finally»
        ((do
          monadLift (IO.Promise.resolve (.ok ()) started : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks gate
          return 1) : LeanIn.Task.EAsync IO.Error Nat)
        (LeanIn.Task.Async.ofIO (cleanups.modify (· + 1)))
    let h ← LeanIn.Task.JoinSet.spawn set member
    let _ ← Runtime.Leaf.awaitPromiseE hooks started
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown set)
    let cleanedAtShutdown ← cleanups.get
    -- The saved handle, awaited publicly only after the first shutdown returned: its cancellation is the value.
    let result ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)
    -- The rejection rides in the spawn's `Except` channel; catching it as a value keeps the scenario running.
    let refusal? ← (try
        let h ← LeanIn.Task.JoinSet.spawn set (do
          monadLift (closedBodyRan.set true : BaseIO Unit)
          return 99)
        -- If the rejection is disabled (the separate mutant), the body above runs and records itself, and the
        -- returned handle is completed through the public await before continuing: the scenario must not leave
        -- an untracked member or park on one.
        let _ ← LeanIn.Task.Async.await h
        pure (none : Option IO.Error)
      catch err => pure (some err))
    let refusal := match refusal? with
      | some err => s!"error:{err}"
      | none     => "none"
    let bodyRan ← closedBodyRan.get
    let tryAfter ← monadLift (LeanIn.Task.JoinSet.tryJoinNext set)
    let joinAfter ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinNext set)
    let allAfter ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.joinAll set)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.JoinSet.shutdown set)
    let allLabel := if allAfter.isEmpty then "[]" else joinSetOutcomes allAfter
    line.set s!"record:joinset|case=JS6|tryControl={joinSetLabelSome tryControl}|joinControl={joinSetLabelSome joinControl}|allControl={allControlLabel}|members=1|cleanupAtShutdown={cleanedAtShutdown}|shutdown=yes|result={joinSetOutcome result}|spawnAfterClose={refusal}|openBodyRan={openBodyRan}|closedBodyRan={bodyRan}|tryJoinNext={joinSetLabelOpt tryAfter}|joinNext={joinSetLabelOpt joinAfter}|joinAll={allLabel}|secondShutdown=yes"
  match ← Runtime.run e program with
  | .error err => IO.println s!"joinset|case=JS6|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0



/-! ## Registry membership cancellation (`Registry.cancelAll`) — RC1…RC6 -/

/-- A cancellation value's label for an awaited member outcome: `v` when the handle settled with the arm's
cancellation value, otherwise the member's own value. -/
private def registryCancelLabel (v o : Nat) : String :=
  if o == v then "v" else toString o

/-- A member's own value's label: `own` when the awaited outcome is the member's own would-be value. -/
private def registryCancelOwnLabel (own o : Nat) : String :=
  if o == own then "own" else toString o

/-- The report's optional first failure as a record field value. -/
private def registryCancelFailure (f : Option IO.Error) : String :=
  match f with
  | none => "none"
  | some e => s!"some:{toString e}"

/-- Comma-separated decimal values, one entry per member. -/
private def registryCancelNats (xs : List Nat) : String :=
  String.intercalate "," (xs.map toString)

/-- Comma-separated boolean flags, one entry per member. -/
private def registryCancelBools (xs : List Bool) : String :=
  String.intercalate "," (xs.map (fun b => if b then "true" else "false"))

/-- A stage marker on stdout, flushed as it is written, in the join-set driver's grammar. -/
private def registryCancelStage (scenario name : String) : IO Unit := do
  IO.println s!"registrycancel|case={scenario}|stage={name}"
  (← IO.getStdout).flush

/-- A gated member: announces startup, parks on its own gate, then returns its own value; its outer
`Async.finally` increments that member's own cleanup counter. -/
private def registryCancelMember (hooks : Runtime.Hooks)
    (gate started : IO.Promise (Except IO.Error Unit)) (cleanups : IO.Ref Nat) (own : Nat) :
    LeanIn.Task.Async Nat :=
  LeanIn.Task.Async.«finally»
    ((do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromise hooks gate
      return own) : LeanIn.Task.Async Nat)
    (LeanIn.Task.Async.ofIO (cleanups.modify (· + 1)))

/-- A gated member without a counted cleanup, for the pinned-body composition. -/
private def registryCancelPlainMember (hooks : Runtime.Hooks)
    (gate started : IO.Promise (Except IO.Error Unit)) (own : Nat) :
    LeanIn.Task.Async Nat := do
  monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
  let _ ← Runtime.Leaf.awaitPromise hooks gate
  return own

/-- One of RC3's twenty race-window members. -/
private structure RegistryCancelMemberSpec where
  gate : IO.Promise (Except IO.Error Unit)
  started : IO.Promise (Except IO.Error Unit)
  cleanups : IO.Ref Nat
  own : Nat

/-- **RC1.** Three gated members are cancelled through the public registry arm. The report's counts, each
member's token, each awaited handle's outcome and each own cleanup counter are read per member, and the
registry's size is read after the arm and before a drain returns. -/
private def registryCancelRC1 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let r ← LeanIn.Task.Registry.new (α := Nat)
  let g0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let s0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let s1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let s2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let c0 ← IO.mkRef (0 : Nat)
  let c1 ← IO.mkRef (0 : Nat)
  let c2 ← IO.mkRef (0 : Nat)
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let h0 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r (registryCancelMember hooks g0 s0 c0 10))
    let h1 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r (registryCancelMember hooks g1 s1 c1 20))
    let h2 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r (registryCancelMember hooks g2 s2 c2 30))
    let _ ← Runtime.Leaf.awaitPromiseE hooks s0
    let _ ← Runtime.Leaf.awaitPromiseE hooks s1
    let _ ← Runtime.Leaf.awaitPromiseE hooks s2
    monadLift (registryCancelStage "RC1" "gated")
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let report ← monadLift
      (LeanIn.Task.Registry.cancelAll r push 0 : IO LeanIn.Task.Registry.CancelReport)
    monadLift (registryCancelStage "RC1" "cancelled")
    let t0 ← monadLift (h0.token.isSet : BaseIO Bool)
    let t1 ← monadLift (h1.token.isSet : BaseIO Bool)
    let t2 ← monadLift (h2.token.isSet : BaseIO Bool)
    let o0 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h0)
    let o1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h1)
    let o2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
    let cl0 ← c0.get
    let cl1 ← c1.get
    let cl2 ← c2.get
    let sizeAfter ← monadLift (LeanIn.Task.Registry.size r : IO Nat)
    monadLift (registryCancelStage "RC1" "read")
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.drain r)
    monadLift (registryCancelStage "RC1" "drained")
    line.set s!"record:registrycancel|case=RC1|cancelled={report.cancelled}|completed={report.completed}|failure={registryCancelFailure report.failure?}|tokens={registryCancelBools [t0, t1, t2]}|outcomes={registryCancelLabel 0 o0},{registryCancelLabel 0 o1},{registryCancelLabel 0 o2}|cleanups={registryCancelNats [cl0, cl1, cl2]}|sizeAfter={sizeAfter}|drained=yes"
  match ← Runtime.run e program with
  | .error err => IO.println s!"registrycancel|case=RC1|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0

/-- **RC2.** One member is settled with its own value 30 before the arm runs; the other two stay parked.
The arm's classification, the completed member's token and kept value, and the two parked members' tokens and
cancellation outcomes are read per member from their own saved handles. -/
private def registryCancelRC2 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let r ← LeanIn.Task.Registry.new (α := Nat)
  let g0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let g2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let s0 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let s1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let s2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let c0 ← IO.mkRef (0 : Nat)
  let c1 ← IO.mkRef (0 : Nat)
  let c2 ← IO.mkRef (0 : Nat)
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let h0 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r (registryCancelMember hooks g0 s0 c0 10))
    let h1 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r (registryCancelMember hooks g1 s1 c1 20))
    let h2 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r (registryCancelMember hooks g2 s2 c2 30))
    let _ ← Runtime.Leaf.awaitPromiseE hooks s0
    let _ ← Runtime.Leaf.awaitPromiseE hooks s1
    let _ ← Runtime.Leaf.awaitPromiseE hooks s2
    monadLift (registryCancelStage "RC2" "gated")
    -- The completed member: release its gate and publicly await its saved handle, so it is fully settled
    -- with its own value 30 before the arm's probe.
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) g2 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
    monadLift (registryCancelStage "RC2" "completedSettled")
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let report ← monadLift
      (LeanIn.Task.Registry.cancelAll r push 0 : IO LeanIn.Task.Registry.CancelReport)
    monadLift (registryCancelStage "RC2" "cancelled")
    let t0 ← monadLift (h0.token.isSet : BaseIO Bool)
    let t1 ← monadLift (h1.token.isSet : BaseIO Bool)
    let t2 ← monadLift (h2.token.isSet : BaseIO Bool)
    let o0 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h0)
    let o1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h1)
    let o2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h2)
    let cl0 ← c0.get
    let cl1 ← c1.get
    let cl2 ← c2.get
    monadLift (registryCancelStage "RC2" "read")
    line.set s!"record:registrycancel|case=RC2|cancelled={report.cancelled}|completed={report.completed}|failure={registryCancelFailure report.failure?}|completedToken={registryCancelBools [t2]}|completedValue={o2}|tokens={registryCancelBools [t0, t1]}|outcomes={registryCancelLabel 0 o0},{registryCancelLabel 0 o1}|cleanups={registryCancelNats [cl0, cl1, cl2]}"
  match ← Runtime.run e program with
  | .error err => IO.println s!"registrycancel|case=RC2|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0

/-- **RC3.** Twenty members park on their own gates on a two-carrier executor driven through the P-carrier
entry `Runtime.runCarriers`; in one window the driver resolves all twenty gates and immediately calls the
public arm without awaiting in between, so member completion steps can run on the other carrier while the arm's
cancel loop runs on the first. Every saved handle is then awaited and every per-member cleanup counter read.
Which side wins each member's window is scheduling-dependent, so the report's `cancelled`/`completed` fields are
recorded for diagnosis only; the contract asserts the race-invariant exactly-once fields and their sum. -/
private def registryCancelRC3 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Runtime.Executor.newMetered 256 2
  let r ← LeanIn.Task.Registry.new (α := Nat)
  let specs ← (List.range 20).mapM fun i => do
    let gate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let started ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
    let cleanups ← IO.mkRef (0 : Nat)
    pure ({ gate := gate, started := started, cleanups := cleanups, own := 10 + i } :
      RegistryCancelMemberSpec)
  let program : LeanIn.Task.Async String := do
    let hs ← specs.mapM fun spec =>
      LeanIn.Task.Registry.spawn r
        (registryCancelMember hooks spec.gate spec.started spec.cleanups spec.own)
    for spec in specs do
      let _ ← Runtime.Leaf.awaitPromise hooks spec.started
    monadLift (registryCancelStage "RC3" "gated")
    -- One window: all twenty completions are enqueued on the shared route, then the arm runs without
    -- awaiting in between; on two carriers a completion step can interleave with the arm's probe-to-request
    -- window on the other carrier.
    for spec in specs do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) spec.gate : BaseIO Unit)
    monadLift (registryCancelStage "RC3" "released")
    let push ← LeanIn.Task.Async.push
    let report ← monadLift
      (LeanIn.Task.Registry.cancelAll r push 0 : IO LeanIn.Task.Registry.CancelReport)
    monadLift (registryCancelStage "RC3" "cancelled")
    let mut bodySettled := 0
    for h in hs do
      let _ ← LeanIn.Task.Async.await h
      bodySettled := bodySettled + 1
    let mut counts : List Nat := []
    for spec in specs do
      let c ← monadLift (spec.cleanups.get : IO Nat)
      counts := counts ++ [c]
    monadLift (registryCancelStage "RC3" "read")
    return s!"record:registrycancel|case=RC3|bodySettled={bodySettled}|cleanups={registryCancelNats counts}|failure={registryCancelFailure report.failure?}|cancelled={report.cancelled}|completed={report.completed}"
  let outcome ← try
      some <$> Runtime.runCarriers e 2 program
    catch err =>
      IO.println s!"registrycancel|case=RC3|failed={err}"
      pure none
  match outcome with
  | none => return 1
  | some (_, rec) => IO.println rec; return 0

/-- Lift an `EAsync` computation into a pinned body through the shared crossing, as the runtime's pinned
handlers do (`ProcessTest`'s `pinnedAsync` shape). -/
private def registryPinnedAsync {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    Runtime.Pinned α :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync a)

/-- **RC4.** A two-worker metered executor serves the public group route on an ephemeral loopback address;
one same-process loopback client admits the handler. The handler's pinned body spawns two gated members into a
fresh registry, reads its own route with `Async.push`, calls the public arm, awaits both saved handles, and
records the pinned body's report and outcomes into an `IO.Ref` through the owner-only IO helper; the caller
reads it after the route's join and prints the record. -/
private def registryCancelRC4 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let gateA ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gateB ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let startedA ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let startedB ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let resultRef ← IO.mkRef
    "pinnedBodyCaller=no|cancelled=-|completed=-|failure=-|outcomes=-"
  let announceM ← Std.BaseMutex.new
  let announceCv ← Std.Condvar.new
  let announceCell ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    Std.BaseMutex.lock announceM
    announceCell.set (some addr)
    Std.Condvar.notifyAll announceCv
    Std.BaseMutex.unlock announceM
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let prog : LeanIn.Task.EAsync IO.Error String := do
      let reg ← monadLift (LeanIn.Task.Registry.new (α := Nat) :
        IO (LeanIn.Task.Registry Nat))
      let hA ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Registry.spawn reg
          (registryCancelPlainMember hooks gateA startedA 10))
      let hB ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Registry.spawn reg
          (registryCancelPlainMember hooks gateB startedB 20))
      let _ ← Runtime.Leaf.awaitPromiseE hooks startedA
      let _ ← Runtime.Leaf.awaitPromiseE hooks startedB
      monadLift (registryCancelStage "RC4" "gated")
      let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
      let report ← monadLift
        (LeanIn.Task.Registry.cancelAll reg push 0 :
          IO LeanIn.Task.Registry.CancelReport)
      monadLift (registryCancelStage "RC4" "cancelled")
      let oA ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hA)
      let oB ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hB)
      return s!"pinnedBodyCaller=yes|cancelled={report.cancelled}|completed={report.completed}|failure={registryCancelFailure report.failure?}|outcomes={registryCancelLabel 0 oA},{registryCancelLabel 0 oB}"
    let recordObservation : Runtime.Pinned Unit := do
      let text ← registryPinnedAsync prog
      ownerIO pc (resultRef.set text)
    let _ ← Runtime.Pinned.handle recordObservation (fun _ => pure ())
    pure ()
  let server ← IO.asTask (do
    try
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true
        announce body
      match outcome with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))) _root_.Task.Priority.dedicated
  Std.BaseMutex.lock announceM
  Std.Condvar.waitUntil announceCv announceM (do return (← announceCell.get).isSome)
  let addr? ← announceCell.get
  Std.BaseMutex.unlock announceM
  match addr? with
  | none =>
      IO.println "registrycancel|case=RC4|setupError=no announced loopback address"
      return 2
  | some addr =>
      let client ← IO.asTask (do
        Std.Async.Async.block do
          let c ← Std.Async.TCP.Socket.Client.mk
          c.connect addr
          c.shutdown) _root_.Task.Priority.dedicated
      let routeOutcome ← IO.wait server
      let _ ← IO.wait client
      let routeJoined := match routeOutcome with
        | .ok (.ok ()) => "ok"
        | .ok (.error _) => "error"
        | .error _ => "error"
      let fields ← resultRef.get
      IO.println s!"record:registrycancel|case=RC4|{fields}|routeJoined={routeJoined}"
      return 0

/-- **RC5.** A fresh empty registry's arm returns clean counts and leaves the registry usable (`size` zero, a
drain returns), while a non-empty control registry in the same run reports its own cancellation count through
the same arm and record path. -/
private def registryCancelRC5 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let emptyReg ← LeanIn.Task.Registry.new (α := Nat)
  let controlReg ← LeanIn.Task.Registry.new (α := Nat)
  let gC ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sC ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let hC ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn controlReg
        (registryCancelPlainMember hooks gC sC 10))
    let _ ← Runtime.Leaf.awaitPromiseE hooks sC
    monadLift (registryCancelStage "RC5" "gated")
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let report ← monadLift
      (LeanIn.Task.Registry.cancelAll emptyReg push 0 :
        IO LeanIn.Task.Registry.CancelReport)
    let sizeAfter ← monadLift (LeanIn.Task.Registry.size emptyReg : IO Nat)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.drain emptyReg)
    monadLift (registryCancelStage "RC5" "emptyDone")
    let controlReport ← monadLift
      (LeanIn.Task.Registry.cancelAll controlReg push 0 :
        IO LeanIn.Task.Registry.CancelReport)
    monadLift (registryCancelStage "RC5" "cancelled")
    -- Hygiene for the control member; its own token is the affirmative control's subject, not a Then field.
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) gC : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hC)
    monadLift (registryCancelStage "RC5" "read")
    line.set s!"record:registrycancel|case=RC5|cancelled={report.cancelled}|completed={report.completed}|failure={registryCancelFailure report.failure?}|sizeAfter={sizeAfter}|drained=yes|controlCancelled={controlReport.cancelled}"
  match ← Runtime.run e program with
  | .error err => IO.println s!"registrycancel|case=RC5|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0

/-- **RC6.** M1 and M3 are in `r1`; M2 is in `r2`. M1 and M2 spawn children C1 and C2 into their registries
before the arm; M3's counted cleanup spawns C3 into `r1` only because of the cancellation, strictly after the
snapshot. The arm on `r1` cancels C1 like any snapshot member, leaves C3 and `r2`'s members untouched, and
reports only `r1`'s snapshot membership. -/
private def registryCancelRC6 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let r1 ← LeanIn.Task.Registry.new (α := Nat)
  let r2 ← LeanIn.Task.Registry.new (α := Nat)
  let gM1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gM2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gM3 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gC1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let gC2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sM1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sM2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sM3 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sC1 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let sC2 ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupM3 ← IO.mkRef (0 : Nat)
  let hC1Ref ← IO.mkRef (none : Option (LeanIn.Task.Task Nat))
  let hC2Ref ← IO.mkRef (none : Option (LeanIn.Task.Task Nat))
  let hC3Ref ← IO.mkRef (none : Option (LeanIn.Task.Task Nat))
  let line ← IO.mkRef ""
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let c1Body : LeanIn.Task.Async Nat := do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) sC1 : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromise hooks gC1
      return 100
    let c2Body : LeanIn.Task.Async Nat := do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) sC2 : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromise hooks gC2
      return 200
    let c3Body : LeanIn.Task.Async Nat := do
      return 300
    let m1Body : LeanIn.Task.Async Nat := do
      let c1 ← LeanIn.Task.Registry.spawn r1 c1Body
      monadLift (hC1Ref.set (some c1) : IO Unit)
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) sM1 : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromise hooks gM1
      return 10
    let m2Body : LeanIn.Task.Async Nat := do
      let c2 ← LeanIn.Task.Registry.spawn r2 c2Body
      monadLift (hC2Ref.set (some c2) : IO Unit)
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) sM2 : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromise hooks gM2
      return 20
    let m3Body : LeanIn.Task.Async Nat := do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) sM3 : BaseIO Unit)
      let _ ← Runtime.Leaf.awaitPromise hooks gM3
      return 30
    let m3Final : LeanIn.Task.Async Unit := do
      monadLift (cleanupM3.modify (· + 1) : IO Unit)
      let c3 ← LeanIn.Task.Registry.spawn r1 c3Body
      monadLift (hC3Ref.set (some c3) : IO Unit)
    let hM1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.spawn r1 m1Body)
    let hM3 ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Registry.spawn r1 (LeanIn.Task.Async.«finally» m3Body m3Final))
    let hM2 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Registry.spawn r2 m2Body)
    let _ ← Runtime.Leaf.awaitPromiseE hooks sM1
    let _ ← Runtime.Leaf.awaitPromiseE hooks sC1
    let _ ← Runtime.Leaf.awaitPromiseE hooks sM2
    let _ ← Runtime.Leaf.awaitPromiseE hooks sC2
    let _ ← Runtime.Leaf.awaitPromiseE hooks sM3
    monadLift (registryCancelStage "RC6" "gated")
    let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
    let report ← monadLift
      (LeanIn.Task.Registry.cancelAll r1 push 0 : IO LeanIn.Task.Registry.CancelReport)
    monadLift (registryCancelStage "RC6" "cancelled")
    let hC1? ← hC1Ref.get
    let hC1 ← match hC1? with
      | some h => pure h
      | none => throw (.userError "registry-cancel RC6: child C1 handle missing")
    let hC2? ← hC2Ref.get
    let hC2 ← match hC2? with
      | some h => pure h
      | none => throw (.userError "registry-cancel RC6: child C2 handle missing")
    -- Token flags are read after the arm and before any gate release.
    let tC1 ← monadLift (hC1.token.isSet : BaseIO Bool)
    let tM2 ← monadLift (hM2.token.isSet : BaseIO Bool)
    let tC2 ← monadLift (hC2.token.isSet : BaseIO Bool)
    let _ ← monadLift (hM1.token.isSet : BaseIO Bool)
    let _ ← monadLift (hM3.token.isSet : BaseIO Bool)
    monadLift (registryCancelStage "RC6" "tokensRead")
    -- The r1 members settle through the arm; awaiting M3 waits for its cleanup to reach terminal, so the
    -- child C3 its cleanup registered exists by then.
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hM1)
    let oC1 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hC1)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hM3)
    let hC3? ← hC3Ref.get
    let hC3 ← match hC3? with
      | some h => pure h
      | none => throw (.userError "registry-cancel RC6: child C3 handle missing after M3's cleanup")
    let tC3 ← monadLift (hC3.token.isSet : BaseIO Bool)
    let oC3 ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hC3)
    -- Hygiene: r2's members were not the arm's target; release their gates and await them so none stays parked.
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) gM2 : BaseIO Unit)
    monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) gC2 : BaseIO Unit)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hM2)
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await hC2)
    let m3Cleanup ← cleanupM3.get
    monadLift (registryCancelStage "RC6" "read")
    line.set s!"record:registrycancel|case=RC6|cancelled={report.cancelled}|completed={report.completed}|failure={registryCancelFailure report.failure?}|nestedBeforeToken={registryCancelBools [tC1]}|nestedBeforeValue={registryCancelLabel 0 oC1}|nestedAfterToken={registryCancelBools [tC3]}|nestedAfterValue={registryCancelOwnLabel 300 oC3}|otherRegistryToken={registryCancelBools [tC2]}|otherRegistryOwnToken={registryCancelBools [tM2]}|m3Cleanup={m3Cleanup}"
  match ← Runtime.run e program with
  | .error err => IO.println s!"registrycancel|case=RC6|failed={err}"; return 1
  | .ok () => IO.println (← line.get); return 0


private def renderRecvResult : LeanIn.Task.Sync.RecvResult Nat → String
  | .value v => s!"value:{v}"
  | .empty => "empty"
  | .closed => "closed"

private def renderOption {α : Type} (render : α → String) : Option α → String
  | none => "none"
  | some v => s!"some:{render v}"

/-- **DC1 — the deadline wins and the loser's registrations are retired.**

A loser body records `start`, parks on `Runtime.Leaf.awaitPromiseE hooks p`, and would record `after` when that
park completes. The deadline is at virtual instant 10; a sentinel spawned after the race starts sleeps to
instant 2 and reads `Runtime.Hooks.size hooks` while the loser is parked. The root records the registry size
after the win, resolves `p`, then sleeps past instant 50 and records `done`. The affirmative control runs
`recordAfter` for real on a separate clean clock and reads the marker with the same containment test before
the list is cleared. Nothing here reads a live clock, sleeps for real or touches the loop.

Diagnostic: `lake exe controls --deadline-cancel-dc1`. -/
private def deadlineCancelDc1 : IO UInt32 := do
  let events ← IO.mkRef ([] : List String)
  let recordAfter : LeanIn.Task.Async Unit :=
    LeanIn.Task.Async.ofIO (events.modify (· ++ ["after"]) : IO Unit)
  let hcControl ← Runtime.HarnessClock.new
  let cControl := Runtime.HarnessClock.clock hcControl
  let eControl ← Sched.Executor.new LeanIn.Task.Item 256 1
  let _ ← Runtime.runVirtual hcControl eControl (do
    Runtime.Time.sleep cControl 5
    recordAfter)
  let afterDetectedWhenPresent := (← events.get).contains "after"
  events.set []
  let hooks ← Runtime.Hooks.new
  let p ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let sizeWhenLiveRef ← IO.mkRef (0 : Nat)
  let sizeAfterWinRef ← IO.mkRef (0 : Nat)
  let doneRef ← IO.mkRef false
  let outcomeRef ← IO.mkRef "error"
  let loser : LeanIn.Task.Async Unit := do
    events.modify (· ++ ["start"])
    let _ ← Runtime.Leaf.awaitPromiseE hooks p
    recordAfter
  let program : LeanIn.Task.Async Unit := do
    let raceHandle ← LeanIn.Task.Async.spawn (Runtime.Time.withDeadline hooks clock 10 loser)
    let _ ← LeanIn.Task.Async.spawn (do
      Runtime.Time.sleep clock 2
      let sz ← LeanIn.Task.Async.ofIO (Runtime.Hooks.size hooks)
      sizeWhenLiveRef.set sz)
    let outcome ← LeanIn.Task.Async.await raceHandle
    let sizeAfterWin ← LeanIn.Task.Async.ofIO (Runtime.Hooks.size hooks)
    sizeAfterWinRef.set sizeAfterWin
    outcomeRef.set (renderOption (fun (_ : Unit) => "unit") outcome)
    let _ ← LeanIn.Task.Async.ofIO ((IO.Promise.resolve (.ok ()) p) : IO Unit)
    Runtime.Time.sleep clock 40
    doneRef.set true
  let _ ← Runtime.runVirtual hc e program
  let recorded ← events.get
  let started := recorded.contains "start"
  let after := recorded.contains "after"
  let outcome ← outcomeRef.get
  let sizeWhenLive ← sizeWhenLiveRef.get
  let sizeAfterWin ← sizeAfterWinRef.get
  let done ← doneRef.get
  IO.println s!"deadlineCancel|scenario=DC1|outcome={outcome}|start={started}|after={after}|afterDetectedWhenPresent={afterDetectedWhenPresent}|sizeWhenLive={sizeWhenLive}|sizeAfterWin={sizeAfterWin}|done={done}"
  return 0

/-- **DC2 — the task wins and the deadline's wheel entry is retired eagerly.**

The winner sleeps to virtual instant 2 and records its own value `41`; the deadline is at instant 10. The
root reads `HarnessClock.pending` while both the winner's sleep and the deadline are armed, awaits the race,
reads `HarnessClock.pending` again before any further advance, then sleeps past instant 10 and records `done`.
The `pendingWhenArmed` reading is the affirmative control for the same reader that must see the entry gone.

Diagnostic: `lake exe controls --deadline-cancel-dc2`. -/
private def deadlineCancelDc2 : IO UInt32 := do
  let winnerRecorded ← IO.mkRef (0 : Nat)
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let pendingArmedRef ← IO.mkRef (0 : Nat)
  let pendingAfterRef ← IO.mkRef (0 : Nat)
  let outcomeRef ← IO.mkRef "error"
  let doneRef ← IO.mkRef false
  let winner : LeanIn.Task.Async Nat := do
    let v := 41
    winnerRecorded.set v
    Runtime.Time.sleep clock 2
    pure v
  let hooks ← Runtime.Hooks.new
  let program : LeanIn.Task.Async Unit := do
    let raceHandle ← LeanIn.Task.Async.spawn (Runtime.Time.withDeadline hooks clock 10 winner)
    Runtime.Time.sleep clock 0
    let armed ← LeanIn.Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    pendingArmedRef.set armed
    let outcome ← LeanIn.Task.Async.await raceHandle
    let afterWin ← LeanIn.Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    pendingAfterRef.set afterWin
    outcomeRef.set (renderOption (fun v => toString v) outcome)
    Runtime.Time.sleep clock 20
    doneRef.set true
  let _ ← Runtime.runVirtual hc e program
  let outcome ← outcomeRef.get
  let winnerValue ← winnerRecorded.get
  let pendingWhenArmed ← pendingArmedRef.get
  let pendingAfterWin ← pendingAfterRef.get
  let done ← doneRef.get
  IO.println s!"deadlineCancel|scenario=DC2|outcome={outcome}|winnerValue={winnerValue}|pendingWhenArmed={pendingWhenArmed}|pendingAfterWin={pendingAfterWin}|done={done}"
  return 0

/-- **DC3 — loser cancellation runs the body's cleanup path exactly once.**

The loser body parks on `Runtime.Leaf.awaitPromiseE hooks p` inside `Task.Async.«finally»`; its finalizer parks on
`q`, records `fin` into the count and resolves `p`. After the race returns `none`, the root records
`sizeBeforeFin`, releases `q`, awaits `p` through a separate root `Hooks` instance, advances, and records
`finCount` and `sizeAfterFin`.

Diagnostic: `lake exe controls --deadline-cancel-dc3`. -/
private def deadlineCancelDc3 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let finHooks ← Runtime.Hooks.new
  let p ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let q ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let finCountRef ← IO.mkRef (0 : Nat)
  let beforeRef ← IO.mkRef (0 : Nat)
  let afterRef ← IO.mkRef (0 : Nat)
  let outcomeRef ← IO.mkRef "error"
  let rootHooks ← Runtime.Hooks.new
  let finRun : LeanIn.Task.Async Unit := do
    let _ ← Runtime.Leaf.awaitPromiseE finHooks q
    finCountRef.modify (· + 1)
    let _ ← LeanIn.Task.Async.ofIO ((IO.Promise.resolve (.ok ()) p) : IO Unit)
  let loser : LeanIn.Task.Async Unit :=
    LeanIn.Task.Async.«finally» (do
      let _ ← Runtime.Leaf.awaitPromiseE hooks p
      pure ()) finRun
  let program : LeanIn.Task.Async Unit := do
    let outcome ← Runtime.Time.withDeadline hooks clock 10 loser
    outcomeRef.set (renderOption (fun (_ : Unit) => "unit") outcome)
    let before ← LeanIn.Task.Async.ofIO (Runtime.Hooks.size hooks)
    beforeRef.set before
    let _ ← LeanIn.Task.Async.ofIO ((IO.Promise.resolve (.ok ()) q) : IO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE rootHooks p
    Runtime.Time.sleep clock 5
    let after ← LeanIn.Task.Async.ofIO (Runtime.Hooks.size hooks)
    afterRef.set after
    Runtime.Time.sleep clock 25
  let _ ← Runtime.runVirtual hc e program
  let outcome ← outcomeRef.get
  let finCount ← finCountRef.get
  let sizeBeforeFin ← beforeRef.get
  let sizeAfterFin ← afterRef.get
  IO.println s!"deadlineCancel|scenario=DC3|outcome={outcome}|finCount={finCount}|sizeBeforeFin={sizeBeforeFin}|sizeAfterFin={sizeAfterFin}"
  return 0

/-- **DC4 — a parked loser settles through its own path and nothing is withdrawn.**

The loser spawns a child that runs `Channel.recv ch` and parks awaiting that child; after the deadline wins
at instant 10 the root sends `41`, yields on the harness clock, then reads `tryRecv` and whether the loser
recorded a post-receive marker.

Diagnostic: `lake exe controls --deadline-cancel-dc4`. -/
private def deadlineCancelDc4 : IO UInt32 := do
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let hooks ← Runtime.Hooks.new
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let push := Runtime.sharedPush e
  let events ← IO.mkRef ([] : List String)
  let outcomeRef ← IO.mkRef "error"
  let channelAfterRef ← IO.mkRef "error"
  let loser : LeanIn.Task.Async Unit := do
    events.modify (· ++ ["start"])
    let recvTask ← LeanIn.Task.Async.spawn (LeanIn.Task.Sync.Channel.recv ch)
    let _ ← LeanIn.Task.Async.await recvTask
    events.modify (· ++ ["postRecv"])
  let program : LeanIn.Task.Async Unit := do
    let outcome ← Runtime.Time.withDeadline hooks clock 10 loser
    outcomeRef.set (renderOption (fun (_ : Unit) => "unit") outcome)
    let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.trySend ch 41 push)
    Runtime.Time.sleep clock 5
    let after ← LeanIn.Task.Async.ofIO (LeanIn.Task.Sync.Channel.tryRecv ch push)
    channelAfterRef.set (renderRecvResult after)
  let _ ← Runtime.runVirtual hc e program
  let outcome ← outcomeRef.get
  let recorded ← events.get
  let started := recorded.contains "start"
  let postRecv := recorded.contains "postRecv"
  let channelAfter ← channelAfterRef.get
  IO.println s!"deadlineCancel|scenario=DC4|outcome={outcome}|start={started}|channelAfter={channelAfter}|postRecv={postRecv}"
  return 0

/-- **DC5 — a mid-leaf loser finishes and its result is discarded.**

The loser parks on `Runtime.Leaf.awaitTaskE hooks leafTask`; the leaf is a stock `IO.asTask` gated on a promise and
records `leafRan` in its own body after the gate resolves. After the race returns `none` the root resolves the
gate, joins the leaf through a separate root `Hooks` instance, advances past its wake, and records the loser's
events and `done`.

Diagnostic: `lake exe controls --deadline-cancel-dc5`. -/
private def deadlineCancelDc5 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let rootHooks ← Runtime.Hooks.new
  let g ← (IO.Promise.new : IO (IO.Promise Unit))
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let events ← IO.mkRef ([] : List String)
  let leafRanRef ← IO.mkRef false
  let outcomeRef ← IO.mkRef "error"
  let doneRef ← IO.mkRef false
  let leafTask ← IO.asTask (do
      let _ ← IO.wait (IO.Promise.result? g)
      leafRanRef.set true
      pure (.ok (42 : Nat) : Except IO.Error Nat)) _root_.Task.Priority.dedicated
  let loser : LeanIn.Task.Async Unit := do
    events.modify (· ++ ["start"])
    let _ ← Runtime.Leaf.awaitTaskE hooks leafTask
    events.modify (· ++ ["postLeaf"])
  let program : LeanIn.Task.Async Unit := do
    let outcome ← Runtime.Time.withDeadline hooks clock 10 loser
    outcomeRef.set (renderOption (fun (_ : Unit) => "unit") outcome)
    let _ ← LeanIn.Task.Async.ofIO ((IO.Promise.resolve () g) : IO Unit)
    let _ ← Runtime.Leaf.awaitTaskE rootHooks leafTask
    Runtime.Time.sleep clock 5
    doneRef.set true
  let _ ← Runtime.runVirtual hc e program
  let outcome ← outcomeRef.get
  let recorded ← events.get
  let started := recorded.contains "start"
  let leafRan ← leafRanRef.get
  let postLeaf := recorded.contains "postLeaf"
  let done ← doneRef.get
  IO.println s!"deadlineCancel|scenario=DC5|outcome={outcome}|start={started}|leafRan={leafRan}|postLeaf={postLeaf}|done={done}"
  return 0

/-- **DC6 — the deadline race composes inside a spawned body.**

The root records `rootBefore`, spawns a child through `Task.Async.spawn`, and joins it. The child records
`childStart`, races a loser sleeping to instant 30 against a deadline at instant 10, suspends once more after
the race returns, and returns that outcome; the root records `rootAfter` after the join.

Diagnostic: `lake exe controls --deadline-cancel-dc6`. -/
private def deadlineCancelDc6 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let childStartRef ← IO.mkRef false
  let rootBeforeRef ← IO.mkRef false
  let rootAfterRef ← IO.mkRef false
  let outcomeRef ← IO.mkRef "error"
  let loser : LeanIn.Task.Async Nat := do
    Runtime.Time.sleep clock 30
    pure 42
  let child : LeanIn.Task.Async (Option Nat) := do
    childStartRef.set true
    let outcome ← Runtime.Time.withDeadline hooks clock 10 loser
    Runtime.Time.sleep clock 5
    return outcome
  let program : LeanIn.Task.Async Unit := do
    rootBeforeRef.set true
    let handle ← LeanIn.Task.Async.spawn child
    let outcome ← LeanIn.Task.Async.await handle
    rootAfterRef.set true
    outcomeRef.set (renderOption (fun v => toString v) outcome)
  let _ ← Runtime.runVirtual hc e program
  let childOutcome ← outcomeRef.get
  let childStart ← childStartRef.get
  let rootBefore ← rootBeforeRef.get
  let rootAfter ← rootAfterRef.get
  IO.println s!"deadlineCancel|scenario=DC6|childOutcome={childOutcome}|childStart={childStart}|rootBefore={rootBefore}|rootAfter={rootAfter}"
  return 0


/-! ## Signals as executor events (`--signal SG1`…`SG7`)

The controls client for the per-delivery signal watcher family: one record line
`record:signal|case=<SG-id>|<key>=<value>|...` printed last, progress markers
`signal|case=<SG-id>|stage=<name>` flushed as each stage is reached, and a `failed=` marker when a setup
step cannot complete. The shared staging is one executor with one carrier, the watcher arm+await spawned as
a task on that carrier, and a dedicated raiser thread parked on a mutex/condition-variable gate that performs
one `npUvRaise` from inside the thread once the mode releases it. Arming is synchronised by the SC28
poll-count-advance idiom — two completed bounded polls of the carrier's own loop after the arming step
records its `armed` event — never a sleep and never a live clock: an armed per-delivery watcher keeps the
carrier's shift in its bounded poll (the idle step's armed-watcher check), so the loop's completed poll count
advances and the mode spins until two advances past the arming event. Delivery signum is SIGWINCH (28 on
Linux), whose default disposition is ignore, so the unarmed-window raise is survivable and its loss is the
kernel-semantics observation. -/

/-- The delivery signum the signal scenarios self-raise: SIGWINCH (28 on Linux), whose default disposition
is ignore. -/
private def signalWinch : Nat := 28

/-- One-shot event: a flag under a lock and a condition variable to park on, signalled under the same lock
the waiter re-checks it under. -/
private structure SignalEvent where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def SignalEvent.new : IO SignalEvent := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def SignalEvent.signal (ev : SignalEvent) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def SignalEvent.wait (ev : SignalEvent) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def SignalEvent.isSet (ev : SignalEvent) : IO Bool :=
  ev.state.atomically do pure (← get)

/-- One scenario's ordered observation log: each event takes the next value of one monotone sequence
counter under the same lock that appends it, so a relation between "delivery resolved", "scope
cancelled", "stop started/returned" and "watcher retired" is read from the recorded order rather than
from a clock or a constant. -/
private structure SignalOrder where
  state : Std.Mutex (Nat × List (Nat × String))

private def SignalOrder.new : IO SignalOrder := do
  return { state := ← Std.Mutex.new ((0 : Nat), ([] : List (Nat × String))) }

private def SignalOrder.add (o : SignalOrder) (name : String) : IO Unit :=
  o.state.atomically do
    let (next, xs) ← get
    set (next + 1, xs ++ [(next, name)])

private def SignalOrder.snapshot (o : SignalOrder) : IO (List (Nat × String)) :=
  o.state.atomically do pure (← get).2

/-- Whether `first` was logged before `second` (both present). -/
private def signalOrderBefore (events : List (Nat × String)) (first second : String) : Bool :=
  match events.find? (fun p => p.2 == first), events.find? (fun p => p.2 == second) with
  | some (i, _), some (j, _) => i < j
  | _, _ => false

/-- Bounded spin, with no delay, until `ready` holds: a blocked or lost event yields `false` and a
recorded pending field rather than a sleep or an unbounded wait. -/
private def signalWaitFlag (maxSpins : Nat) (ready : IO Bool) : IO Bool := do
  let mut ok ← ready
  let mut spins := 0
  while !ok && spins < maxSpins do
    ok ← ready
    spins := spins + 1
  return ok

/-- A stage marker on stdout, flushed as written, so a watchdog kill leaves the last stage reached. -/
private def signalStage (scenario name : String) : IO Unit := do
  IO.println s!"signal|case={scenario}|stage={name}"
  (← IO.getStdout).flush

/-- An awaited signal outcome as its record value: the delivered signum `ok:<n>` or the typed error. -/
private def signalOutcomeText : Except IO.Error Int → String
  | .ok n => s!"ok:{n}"
  | .error err => s!"error:{err}"

/-- One watcher's observation cell: the settled outcome, its resolution count, and the arming/settlement
events the mode synchronises on. -/
private structure SignalWatchState where
  result      : Std.Mutex (Option (Except IO.Error Int))
  resolutions : Std.Mutex Nat
  armed       : SignalEvent
  settled     : SignalEvent

private def SignalWatchState.new : IO SignalWatchState := do
  return { result := ← Std.Mutex.new (none : Option (Except IO.Error Int)),
           resolutions := ← Std.Mutex.new (0 : Nat),
           armed := ← SignalEvent.new,
           settled := ← SignalEvent.new }

private def SignalWatchState.settle (s : SignalWatchState) (value : Except IO.Error Int) : IO Unit := do
  s.result.atomically do set (some value)
  s.resolutions.atomically do modify (· + 1)
  SignalEvent.signal s.settled

private def SignalWatchState.resultNow (s : SignalWatchState) : IO (Option (Except IO.Error Int)) :=
  s.result.atomically do pure (← get)

private def SignalWatchState.resolutionCount (s : SignalWatchState) : IO Nat :=
  s.resolutions.atomically do pure (← get)

/-- The arm+await body spawned on a carrier: arm one per-delivery watcher for `signum` on the carrier's own
loop (recording `armed` once the start submission is queued), then await its single delivery and record the
settled outcome and resolution count. -/
private def signalWatcherBody (signum : Nat)
    (state : SignalWatchState) : LeanIn.Task.Async (Except IO.Error Int) := do
  match ← Runtime.Io.armSignalWatcher signum with
  | .error err =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let _ ← LeanIn.Task.Async.ofIO (state.settle (.error err))
      pure (.error err)
  | .ok w =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let value ← Runtime.Io.SignalWatcher.await w
      let _ ← LeanIn.Task.Async.ofIO (state.settle value)
      pure value

/-- The registered raiser: a dedicated thread parked on a mutex/condition-variable gate until the mode
releases it, then one `npUvRaise signum` from that thread. -/
private structure SignalRaiser where
  releaseGate : Std.Mutex Bool
  releaseCv   : Std.Condvar
  done        : Std.Mutex (Option UInt32)
  doneCv      : Std.Condvar
  task        : _root_.Task (Except IO.Error UInt32)

private def SignalRaiser.start (signum : Nat) : IO SignalRaiser := do
  let releaseGate ← Std.Mutex.new false
  let releaseCv ← Std.Condvar.new
  let done ← Std.Mutex.new (none : Option UInt32)
  let doneCv ← Std.Condvar.new
  let task ← IO.asTask (do
      releaseGate.atomicallyOnce releaseCv (pred := do return (← get)) (k := pure ())
      let rc ← Runtime.Io.npUvRaise signum.toUInt32
      done.atomically do
        set (some rc)
        doneCv.notifyAll
      return rc) _root_.Task.Priority.dedicated
  return { releaseGate, releaseCv, done, doneCv, task }

private def SignalRaiser.fire (r : SignalRaiser) : IO UInt32 := do
  r.releaseGate.atomically do
    set true
    r.releaseCv.notifyAll
  r.done.atomicallyOnce r.doneCv (pred := do return (← get).isSome) (k := pure ())
  match ← IO.wait r.task with
  | .ok rc => return rc
  | .error err => throw err

/-- A carrier's completed-bounded-poll count, read from the public carrier capability. -/
private def signalPollCount (carriers : Runtime.Carriers 256) (worker : Nat) : IO Nat := do
  let rows ← carriers.loopObservations
  match rows.find? (fun row => row.workerIndex == worker) with
  | some row => return row.pollCount
  | none => throw (IO.userError s!"controls --signal: no carrier row for worker {worker}")

/-- Spin, with no delay, until the worker's completed poll count has advanced `advances` past `before`;
bounded, so a stalled loop fails loudly instead of spinning forever. -/
private def signalAwaitPollAdvances (carriers : Runtime.Carriers 256) (worker : Nat)
    (before advances : Nat) : IO Unit := do
  let target := before + advances
  let mut seen := before
  let mut spins := 0
  while seen < target && spins < 5000000 do
    seen ← signalPollCount carriers worker
    spins := spins + 1
  if seen < target then
    throw (IO.userError
      s!"controls --signal: worker {worker}'s pollCount did not reach {target} (read {seen})")

/-- Spin, with no delay and bounded by completed poll advances and iterations, until `ready` holds or the
loop made no progress. Returns whether `ready` held. -/
private def signalAwaitReady (carriers : Runtime.Carriers 256) (worker maxAdvances : Nat)
    (ready : IO Bool) : IO Bool := do
  let mut ok ← ready
  let mut advances := 0
  while !ok && advances < maxAdvances do
    let before ← signalPollCount carriers worker
    let mut seen := before
    let mut spins := 0
    while !ok && seen == before && spins < 2000000 do
      ok ← ready
      if !ok then
        seen ← signalPollCount carriers worker
        spins := spins + 1
    if !ok then
      if seen == before then
        advances := maxAdvances
      else
        advances := advances + 1
  return ok

/-- Run one signal scenario on a fresh executor with one carrier: one record line printed last on success,
or a flushed `failed=` marker and a nonzero exit when a setup step cannot complete. -/
private def runSignalScenario (caseId : String)
    (body : Runtime.Executor 256 → Runtime.Carriers 256 → IO (Except String String)) :
    IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← Runtime.startCarriers e 1
  let outcome ← try
      body e carriers
    catch err =>
      pure (.error s!"{err}")
  let mut joinFailure : Option String := none
  try
    carriers.stop
    carriers.join
  catch err =>
    joinFailure := some s!"{err}"
  match outcome with
  | .error msg =>
      IO.println s!"signal|case={caseId}|failed={msg}"
      return 1
  | .ok record =>
      match joinFailure with
      | some msg =>
          IO.println s!"signal|case={caseId}|failed=carrier join: {msg}"
          return 1
      | none =>
          IO.println record
          return 0

/-- **SG1 — delivery resolves a parked watcher.** One self-raised SIGWINCH resolves the arming task's
awaited watcher exactly once with 28, with the await parked before the raise. -/
private def signalSG1 : IO UInt32 :=
  runSignalScenario "SG1" fun e carriers => do
    signalStage "SG1" "start"
    let state ← SignalWatchState.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalWatcherBody signalWinch state)
    SignalEvent.wait state.armed
    signalStage "SG1" "armed"
    let before ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before 2
    signalStage "SG1" "advanced"
    let resultBefore ← state.resultNow
    let parkedBefore := match resultBefore with | none => 1 | some _ => 0
    let raiser ← SignalRaiser.start signalWinch
    let rc ← raiser.fire
    if rc != 0 then
      return .error s!"npUvRaise({signalWinch}) returned {rc}"
    signalStage "SG1" "raised"
    let _ ← signalAwaitReady carriers 0 50 (do return (← state.resultNow).isSome)
    signalStage "SG1" "resolved"
    match ← state.resultNow with
    | some value =>
        let resolutions ← state.resolutionCount
        return .ok s!"record:signal|case=SG1|resolve={signalOutcomeText value}|resolutions={resolutions}|parkedBefore={parkedBefore}"
    | none =>
        let resolutions ← state.resolutionCount
        return .ok s!"record:signal|case=SG1|resolve=pending|resolutions={resolutions}|parkedBefore={parkedBefore}"

/-- **SG2 — re-arm gap honesty.** The affirmative control resolves an armed watcher with a raise; a second
raise while unarmed is lost; the rearmed watcher stays unresolved through a bounded settle window and then
resolves exactly once on the post-arm raise. -/
private def signalSG2 : IO UInt32 :=
  runSignalScenario "SG2" fun e carriers => do
    signalStage "SG2" "start"
    -- (1) affirmative control first: arm W1, poll-advance, raise -> controlResolve.
    let w1 ← SignalWatchState.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalWatcherBody signalWinch w1)
    SignalEvent.wait w1.armed
    signalStage "SG2" "armed"
    let before1 ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before1 2
    signalStage "SG2" "advanced"
    let raiser1 ← SignalRaiser.start signalWinch
    let rc1 ← raiser1.fire
    if rc1 != 0 then
      return .error s!"npUvRaise({signalWinch}) control returned {rc1}"
    signalStage "SG2" "raised"
    let _ ← signalAwaitReady carriers 0 50 (do return (← w1.resultNow).isSome)
    let controlResolve ← match ← w1.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    signalStage "SG2" "controlResolved"
    -- (2) raise again while no watcher is armed; SIGWINCH's SIG_DFL ignore makes it survivable.
    let raiserGap ← SignalRaiser.start signalWinch
    let rcGap ← raiserGap.fire
    if rcGap != 0 then
      return .error s!"npUvRaise({signalWinch}) gap returned {rcGap}"
    signalStage "SG2" "gapRaised"
    -- (3) arm W2, poll-advance, then a bounded settle window with no raise.
    let w2 ← SignalWatchState.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalWatcherBody signalWinch w2)
    SignalEvent.wait w2.armed
    signalStage "SG2" "rearmed"
    let before2 ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before2 2
    let beforeWindow ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 beforeWindow 4
    let gapResolutions ← w2.resolutionCount
    signalStage "SG2" "gapChecked"
    -- (4) the post-arm raise -> finalResolve, finalResolutions.
    let settledAtWindow := (← w2.resultNow).isSome
    let raiserFinal ← SignalRaiser.start signalWinch
    let rcFinal ← raiserFinal.fire
    if rcFinal != 0 then
      return .error s!"npUvRaise({signalWinch}) final returned {rcFinal}"
    signalStage "SG2" "finalRaised"
    if !settledAtWindow then
      let _ ← signalAwaitReady carriers 0 50 (do return (← w2.resultNow).isSome)
    signalStage "SG2" "finalResolved"
    let finalResolve ← match ← w2.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let finalResolutions ← w2.resolutionCount
    return .ok s!"record:signal|case=SG2|controlResolve={controlResolve}|gapResolutions={gapResolutions}|finalResolve={finalResolve}|finalResolutions={finalResolutions}"

/-- The initiated-stop delivery signum: SIGTERM (15 on Linux), delivered to the armed triggering watcher so
its resolving task triggers the stop. -/
private def signalTerm : Nat := 15

/-- The SG4 triggering watcher body: arm one SIGTERM per-delivery watcher on the carrier, await its delivery,
record the settled outcome and its resolution count, log `deliveryResolved` when the awaitable settled with a
positive delivered signum (or `triggerNonDelivery` otherwise), cancel the root scope, log `scopeCancelled`,
trigger the stop (`Runtime.Io.stop`, which aborts every carrier loop and retires the still-armed watcher), log
`stopReturned`, and signal `done`. The done event is signalled on every exit so the mode reports a
pending/error record instead of hanging. -/
private def signalStopTriggerBody (signum : Nat) (state : SignalWatchState)
    (rootScope : Runtime.Scope) (order : SignalOrder) (done : SignalEvent) :
    LeanIn.Task.Async (Except IO.Error Int) := do
  match ← Runtime.Io.armSignalWatcher signum with
  | .error err =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let _ ← LeanIn.Task.Async.ofIO (state.settle (.error err))
      let _ ← LeanIn.Task.Async.ofIO (order.add "triggerNonDelivery")
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal done)
      pure (.error err)
  | .ok w =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let value ← Runtime.Io.SignalWatcher.await w
      let delivered := match value with
        | .ok n => decide (n > 0)
        | .error _ => false
      let _ ← LeanIn.Task.Async.ofIO (state.settle value)
      let _ ← LeanIn.Task.Async.ofIO
        (order.add (if delivered then "deliveryResolved" else "triggerNonDelivery"))
      let _ ← LeanIn.Task.Async.ofIO (Runtime.Scope.cancelNow rootScope)
      let _ ← LeanIn.Task.Async.ofIO (order.add "scopeCancelled")
      let _ ← LeanIn.Task.Async.ofIO (order.add "stopStarting")
      let _ ← LeanIn.Task.Async.ofIO (Runtime.Io.stop)
      let _ ← LeanIn.Task.Async.ofIO (order.add "stopReturned")
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal done)
      pure value

/-- A watcher body for a delivery-only watcher: arm one per-delivery watcher for `signum` on the carrier and
await its settlement, logging `deliveryResolved` when the awaitable settled with a positive delivered signum
(or `triggerNonDelivery` otherwise), so an ordering relation is read from the observed settlement sequence. -/
private def signalDeliveryBody (signum : Nat) (state : SignalWatchState)
    (order : SignalOrder) : LeanIn.Task.Async (Except IO.Error Int) := do
  match ← Runtime.Io.armSignalWatcher signum with
  | .error err =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let _ ← LeanIn.Task.Async.ofIO (state.settle (.error err))
      let _ ← LeanIn.Task.Async.ofIO (order.add "triggerNonDelivery")
      pure (.error err)
  | .ok w =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let value ← Runtime.Io.SignalWatcher.await w
      let delivered := match value with
        | .ok n => decide (n > 0)
        | .error _ => false
      let _ ← LeanIn.Task.Async.ofIO (state.settle value)
      let _ ← LeanIn.Task.Async.ofIO
        (order.add (if delivered then "deliveryResolved" else "triggerNonDelivery"))
      pure value

/-- The SG4 still-armed watcher body: arm one per-delivery watcher for `signum` on the same carrier and await
its settlement. It logs `retirementResolved` when the awaitable settled with the teardown sentinel `ok:0` (or
`victimNonRetirement` otherwise), so the record's ordering relation is read from the observed settlement
sequence. -/
private def signalStopVictimBody (signum : Nat) (state : SignalWatchState)
    (order : SignalOrder) : LeanIn.Task.Async (Except IO.Error Int) := do
  match ← Runtime.Io.armSignalWatcher signum with
  | .error err =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let _ ← LeanIn.Task.Async.ofIO (state.settle (.error err))
      let _ ← LeanIn.Task.Async.ofIO (order.add "victimNonRetirement")
      pure (.error err)
  | .ok w =>
      let _ ← LeanIn.Task.Async.ofIO (SignalEvent.signal state.armed)
      let value ← Runtime.Io.SignalWatcher.await w
      let retired := match value with
        | .ok n => decide (n == 0)
        | .error _ => false
      let _ ← LeanIn.Task.Async.ofIO (state.settle value)
      let _ ← LeanIn.Task.Async.ofIO
        (order.add (if retired then "retirementResolved" else "victimNonRetirement"))
      pure value

/-- **SG4 — stop-path retirement under drain-settlement ordering.** One self-raised SIGTERM resolves the
triggering watcher's awaitable with `ok:15`; the resolving task cancels the root scope and triggers the stop
(`Runtime.Io.stop`), whose carrier-loop abort retires a second still-armed SIGWINCH watcher exactly once with
`ok:0`. The record binds the triggering watcher's own settled value and count, the still-armed watcher's own
retired value and count, and the ordering relations between delivery resolution, root-scope cancellation and
the stop's retirement (`deliverBeforeRetire`, `scopeAfterResolve`). -/
private def signalSG4 : IO UInt32 :=
  runSignalScenario "SG4" fun e carriers => do
    signalStage "SG4" "start"
    let trigger ← SignalWatchState.new
    let victim ← SignalWatchState.new
    let order ← SignalOrder.new
    let done ← SignalEvent.new
    let rootScope ← Runtime.Scope.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal
      (signalStopTriggerBody signalTerm trigger rootScope order done)
    SignalEvent.wait trigger.armed
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal
      (signalStopVictimBody signalWinch victim order)
    SignalEvent.wait victim.armed
    signalStage "SG4" "armed"
    let before ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before 2
    signalStage "SG4" "advanced"
    let retireArmed ← SignalEvent.isSet victim.armed
    let raiser ← SignalRaiser.start signalTerm
    let rc ← raiser.fire
    if rc != 0 then
      return .error s!"npUvRaise({signalTerm}) returned {rc}"
    signalStage "SG4" "raised"
    let _ ← signalWaitFlag 50000000 (do
      return (← SignalEvent.isSet done) && (← victim.resultNow).isSome)
    signalStage "SG4" "settled"
    let events ← order.snapshot
    let deliverBeforeRetire := signalOrderBefore events "deliveryResolved" "retirementResolved"
    let scopeAfterResolve := signalOrderBefore events "deliveryResolved" "scopeCancelled"
    let scopeCancelled ← Runtime.Scope.cancelled? rootScope
    let stopReturned ← SignalEvent.isSet done
    let deliverResolve ← match ← trigger.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let deliverResolutions ← trigger.resolutionCount
    let retireResolve ← match ← victim.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let retireResolutions ← victim.resolutionCount
    return .ok s!"record:signal|case=SG4|deliverResolve={deliverResolve}|deliverResolutions={deliverResolutions}|deliverBeforeRetire={if deliverBeforeRetire then "yes" else "no"}|scopeCancelled={if scopeCancelled then "yes" else "no"}|scopeAfterResolve={if scopeAfterResolve then "yes" else "no"}|retireArmed={if retireArmed then "yes" else "no"}|retireResolve={retireResolve}|retireResolutions={retireResolutions}|stopReturned={if stopReturned then "yes" else "no"}"

/-- The SG6 retirement-control signum: SIGURG (23 on Linux), whose default disposition is ignore and which the
scenario never raises. -/
private def signalUrg : Nat := 23

/-- **SG6 — foreign-stop drain settlement.** One carrier arms W1 for SIGWINCH (28) and W2 for SIGURG (23,
never raised). A dedicated raiser thread raises SIGWINCH strictly before the main thread — a non-owner of the
carrier loop — calls `Runtime.Io.stop`. The foreign stopper wakes the loop and waits for one completed
poll-and-dispatch pass before taking the remaining entries, so W1's delivery resolves with `ok:28` before
retirement cancels it, while W2 is retired exactly once with the teardown sentinel `ok:0`. `deliverBeforeStop`
is derived from the monotone settlement log (`deliveryResolved` before `retirementResolved`). -/
private def signalSG6 : IO UInt32 :=
  runSignalScenario "SG6" fun e carriers => do
    signalStage "SG6" "start"
    let w1 ← SignalWatchState.new
    let w2 ← SignalWatchState.new
    let order ← SignalOrder.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalDeliveryBody signalWinch w1 order)
    SignalEvent.wait w1.armed
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalStopVictimBody signalUrg w2 order)
    SignalEvent.wait w2.armed
    signalStage "SG6" "armed"
    let before ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before 2
    signalStage "SG6" "advanced"
    let raiser ← SignalRaiser.start signalWinch
    let rc ← raiser.fire
    if rc != 0 then
      return .error s!"npUvRaise({signalWinch}) returned {rc}"
    signalStage "SG6" "raised"
    Runtime.Io.stop
    let stopReturned := true
    signalStage "SG6" "stopped"
    let _ ← signalWaitFlag 50000000 (do
      return (← w1.resultNow).isSome && (← w2.resultNow).isSome)
    signalStage "SG6" "settled"
    let events ← order.snapshot
    let deliverBeforeStop := signalOrderBefore events "deliveryResolved" "retirementResolved"
    let deliverResolve ← match ← w1.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let deliverResolutions ← w1.resolutionCount
    let retireResolve ← match ← w2.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let retireResolutions ← w2.resolutionCount
    return .ok s!"record:signal|case=SG6|deliverResolve={deliverResolve}|deliverResolutions={deliverResolutions}|deliverBeforeStop={if deliverBeforeStop then "yes" else "no"}|retireResolve={retireResolve}|retireResolutions={retireResolutions}|stopReturned={if stopReturned then "yes" else "no"}"

/-- **SG7 — default-context delivery witness.** A per-delivery watcher armed by a step on a thread with no
carrier loop — the calling thread of `Runtime.blockOnWith`'s driver, with a listener bound so the default
context exists and is the arm target — is delivered by a self-raised SIGWINCH after the armed event. The
driver's idle hook applies and polls the default context, keeps the executor cycling with a no-op item, and
bounds the drive with a spin-counted finished predicate, so a driver that does not treat the armed watcher
as work returns with `defaultResolve=pending` instead of parking; with the driver fix the delivery resolves
`ok:28` exactly once. -/
private def signalSG7 : IO UInt32 := do
  signalStage "SG7" "start"
  let outcome : Except String String ← try
      let e ← Sched.Executor.new LeanIn.Task.Item 256 1
      let _listener ← Runtime.Listener.bind (Runtime.loopback 0)
      let state ← SignalWatchState.new
      let cyclesRef ← IO.mkRef (0 : Nat)
      let appliedEvent ← SignalEvent.new
      let goRaise ← SignalEvent.new
      let raiseRcRef ← Std.Mutex.new (none : Option UInt32)
      let maxCycles : Nat := 64
      let _watcher ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalWatcherBody signalWinch state)
      let raiserTask ← IO.asTask (do
          SignalEvent.wait state.armed
          SignalEvent.wait goRaise
          let rc ← Runtime.Io.npUvRaise signalWinch.toUInt32
          raiseRcRef.atomically do set (some rc)) _root_.Task.Priority.dedicated
      let idle : IO Bool := do
          let drove ← Runtime.Io.driveOnce true
          if drove && !(← SignalEvent.isSet appliedEvent) then
            SignalEvent.signal appliedEvent
            unless ← SignalEvent.isSet goRaise do SignalEvent.signal goRaise
          let n ← cyclesRef.modifyGet fun n => (n + 1, n + 1)
          if n >= maxCycles then
            unless ← SignalEvent.isSet goRaise do SignalEvent.signal goRaise
          -- Keep the executor cycling when the native driver had nothing to do, so the bounded finished
          -- predicate is re-checked instead of the driver parking on the executor's condition variable.
          let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (pure ())
          pure true
      let finished : IO Bool := do
          if (← state.resultNow).isSome then return true
          return (← cyclesRef.get) >= maxCycles
      Runtime.Io.takeover
      try
        Runtime.blockOnWith e IO.monoNanosNow idle finished
      finally
        Runtime.Io.releaseDriver
      match ← IO.wait raiserTask with
      | .error err => pure (.error s!"SG7: raiser failed: {err}")
      | .ok _ =>
          match ← raiseRcRef.atomically do pure (← get) with
          | none => pure (.error "SG7: the raiser never ran")
          | some rc =>
              if rc != 0 then
                pure (.error s!"npUvRaise({signalWinch}) returned {rc}")
              else
                let defaultResolve ← match ← state.resultNow with
                  | some value => pure (signalOutcomeText value)
                  | none => pure "pending"
                let defaultResolutions ← state.resolutionCount
                pure (.ok s!"record:signal|case=SG7|defaultResolve={defaultResolve}|defaultResolutions={defaultResolutions}|driveReturned=yes")
    catch err =>
      pure (.error s!"{err}")
  match outcome with
  | .error msg =>
      IO.println s!"signal|case=SG7|failed={msg}"
      return 1
  | .ok record =>
      signalStage "SG7" "done"
      IO.println record
      return 0

/-- **SG3 — N watchers, one signal.** Two separate arms for SIGWINCH on the same carrier both resolve exactly
once from a single delivery. -/
private def signalSG3 : IO UInt32 :=
  runSignalScenario "SG3" fun e carriers => do
    signalStage "SG3" "start"
    let wa ← SignalWatchState.new
    let wb ← SignalWatchState.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalWatcherBody signalWinch wa)
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal (signalWatcherBody signalWinch wb)
    SignalEvent.wait wa.armed
    SignalEvent.wait wb.armed
    signalStage "SG3" "armed"
    let before ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before 2
    signalStage "SG3" "advanced"
    let raiser ← SignalRaiser.start signalWinch
    let rc ← raiser.fire
    if rc != 0 then
      return .error s!"npUvRaise({signalWinch}) returned {rc}"
    signalStage "SG3" "raised"
    let _ ← signalAwaitReady carriers 0 50 (do
      let a ← wa.resultNow
      let b ← wb.resultNow
      return a.isSome && b.isSome)
    signalStage "SG3" "resolved"
    let va ← match ← wa.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let vb ← match ← wb.resultNow with
      | some value => pure (signalOutcomeText value)
      | none => pure "pending"
    let ca ← wa.resolutionCount
    let cb ← wb.resolutionCount
    return .ok s!"record:signal|case=SG3|watcherA={va}|watcherB={vb}|count={ca + cb}"

/-! ### SG5 — bounded-channel signal stream (overflow drop-with-counter and re-arm-gap loss)

The stream wrapper's two documented lies observed at the public boundary. Each phase runs on a fresh
one-carrier executor (so no other watcher of the signum can keep libuv's signal handler registered),
synchronises arming with the carrier's completed-poll count, and synchronises each raise with the
wrapper's public `receivedCount`: the raise is made from the dedicated in-process raiser thread and
the mode waits until the armed loop has observed the delivery and queued its fresh re-arm, then
advances the carrier's poll count so the re-arm submission is applied before the next raise.

Overflow phase (capacity 1): capacity + N raises land while armed with no subscriber draining; the
first is admitted and the N later ones are dropped by the wrapper's drop-with-counter policy, so the
published drop counter reads exactly N and `delivered + drops` equals the raises that landed while
armed. A subscriber then receives the one queued delivery through `SignalChannel.recv`.

Gap phase (capacities 1 and 4): a subscriber parked on `SignalChannel.recv` receives the first
delivery and raises SIGWINCH synchronously from its own carrier step, after the loop has queued its
fresh re-arm submission but before the carrier's next loop poll applies it; the raise lands in the
re-arm gap and the kernel drops it. The bounded poll window shows the wrapper observed no second
delivery and its drop counter is still 0 (the gap loss is not a wrapper drop); a post-gap raise then
delivers the affirmative-control delivery. -/

/-- Run one SG5 phase on its own fresh one-carrier executor, always tearing the carriers down. -/
private def signalWithCarrier {α : Type}
    (body : Runtime.Executor 256 → Runtime.Carriers 256 → IO (Except String α)) :
    IO (Except String α) := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← Runtime.startCarriers e 1
  let outcome ← try
      body e carriers
    catch err =>
      pure (.error s!"{err}")
  let mut joinFailure : Option String := none
  try
    carriers.stop
    carriers.join
  catch err =>
    joinFailure := some s!"{err}"
  match outcome, joinFailure with
  | .error msg, _ => pure (.error msg)
  | .ok _, some msg => pure (.error s!"carrier join: {msg}")
  | .ok v, none => pure (.ok v)

/-- Open a `SignalChannel` on the carrier of `e` by running its public `Runtime.Io.signalChannel`
constructor as a task, waiting boundedly for the constructor to yield its handle. -/
private def signalChannelOpen (e : Runtime.Executor 256) (signum capacity : Nat) :
    IO (Except String Runtime.Io.SignalChannel) := do
  let slot ← Std.Mutex.new (none : Option (Except IO.Error Runtime.Io.SignalChannel))
  let doneEv ← SignalEvent.new
  let body : LeanIn.Task.Async Unit := do
    let r ← Runtime.Io.signalChannel signum capacity
    let _ ← LeanIn.Task.Async.ofIO do
      slot.atomically do set (some r)
      SignalEvent.signal doneEv
    pure ()
  let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal body
  let ok ← signalWaitFlag 50000000 (do return (← SignalEvent.isSet doneEv))
  if !ok then
    return .error "controls --signal SG5: the stream constructor did not return"
  match ← slot.atomically do pure (← get) with
  | some (.ok s) => return .ok s
  | some (.error err) => return .error s!"signalChannel({signum}, {capacity}) failed: {err}"
  | none => return .error "controls --signal SG5: the stream constructor produced no result"

/-- Draining subscriber body: await `count` deliveries through the public `SignalChannel.recv`. -/
private partial def signalChannelDrainLoop (s : Runtime.Io.SignalChannel) (remaining : Nat)
    (acc : List Nat) : LeanIn.Task.Async (Except String (List Nat)) := do
  match remaining with
  | 0 => pure (.ok acc.reverse)
  | n + 1 =>
      match ← Runtime.Io.SignalChannel.recv s with
      | .value v => signalChannelDrainLoop s n (v :: acc)
      | .empty => pure (.error "SignalChannel.recv reported empty")
      | .closed => pure (.error "SignalChannel.recv reported closed while draining")

/-- Spawn a subscriber that drains `count` deliveries through `SignalChannel.recv` and return them. -/
private def signalChannelDrain (e : Runtime.Executor 256) (s : Runtime.Io.SignalChannel)
    (count : Nat) : IO (List Nat) := do
  let slot ← Std.Mutex.new (none : Option (Except String (List Nat)))
  let doneEv ← SignalEvent.new
  let body : LeanIn.Task.Async Unit := do
    let r ← signalChannelDrainLoop s count []
    let _ ← LeanIn.Task.Async.ofIO do
      slot.atomically do set (some r)
      SignalEvent.signal doneEv
    pure ()
  let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal body
  let ok ← signalWaitFlag 50000000 (do return (← SignalEvent.isSet doneEv))
  if !ok then
    throw (IO.userError "SG5: the channel drain did not complete")
  match ← slot.atomically do pure (← get) with
  | some (.ok vals) => return vals
  | some (.error msg) => throw (IO.userError msg)
  | none => throw (IO.userError "SG5: the channel drain produced no result")

/-- **SG5 overflow phase**: one bounded stream of capacity 1 receives 1 admitted and 3 overflow
raises while no subscriber drains; the drop counter must read 3 and the subscriber then drains the
one queued SIGWINCH delivery. -/
private def signalSG5OverflowPhase : IO (Except String (List (String × String))) :=
  signalWithCarrier fun e carriers => do
    signalStage "SG5" "overflowStart"
    let cap := 1
    let extras := 3
    let total := cap + extras
    let s ← match ← signalChannelOpen e signalWinch cap with
      | .ok s => pure s
      | .error msg => throw (IO.userError msg)
    signalStage "SG5" "overflowOpened"
    let before0 ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before0 2
    signalStage "SG5" "overflowArmed"
    for i in List.range total do
      let raiser ← SignalRaiser.start signalWinch
      let rc ← raiser.fire
      if rc != 0 then
        throw (IO.userError s!"npUvRaise({signalWinch}) overflow raise {i} returned {rc}")
      let want := i + 1
      let seen ← signalAwaitReady carriers 0 100 (do return (← s.receivedCount) >= want)
      if !seen then
        throw (IO.userError
          s!"SG5: overflow delivery {want} was not observed by the stream (received {← s.receivedCount})")
      let before ← signalPollCount carriers 0
      signalAwaitPollAdvances carriers 0 before 2
    signalStage "SG5" "overflowFilled"
    let received ← s.receivedCount
    let drops ← s.dropCount
    let values ← signalChannelDrain e s cap
    signalStage "SG5" "overflowDrained"
    let valuesText := String.intercalate "," (values.map toString)
    return .ok [ ("overflowCap", toString cap),
                 ("overflowRaises", toString total),
                 ("overflowReceived", toString received),
                 ("overflowDrops", toString drops),
                 ("overflowDelivered", toString values.length),
                 ("overflowValues", valuesText) ]

/-- The gap-phase subscriber: receive the first delivery through `SignalChannel.recv`, raise
SIGWINCH synchronously from this carrier step (after the loop queued its re-arm submission, before
the carrier's next loop poll applies it), then park on a second receive for the post-gap delivery. -/
private def signalGapConsumerBody (s : Runtime.Io.SignalChannel)
    (firstVal secondVal : Std.Mutex (Option Nat))
    (consumed : Std.Mutex Nat)
    (raiseRc : Std.Mutex (Option UInt32))
    (gapRaised : SignalEvent) : LeanIn.Task.Async Unit := do
  match ← Runtime.Io.SignalChannel.recv s with
  | .value v =>
      let _ ← LeanIn.Task.Async.ofIO do
        firstVal.atomically do set (some v)
        consumed.atomically do modify (· + 1)
      let rc ← LeanIn.Task.Async.ofIO (Runtime.Io.npUvRaise signalWinch.toUInt32)
      let _ ← LeanIn.Task.Async.ofIO do
        raiseRc.atomically do set (some rc)
        SignalEvent.signal gapRaised
      match ← Runtime.Io.SignalChannel.recv s with
      | .value v2 =>
          let _ ← LeanIn.Task.Async.ofIO do
            secondVal.atomically do set (some v2)
            consumed.atomically do modify (· + 1)
          pure ()
      | _ => pure ()
  | _ => pure ()

/-- One gap trial's observations: first and post-gap deliveries, the gap raise's return code, and
the bounded-window readings that make the gap loss distinct from a wrapper drop. -/
private structure SignalGapTrial where
  cap : Nat
  first : Nat
  gapRaiseRc : UInt32
  windowReceived : Nat
  windowDrops : Nat
  windowConsumed : Nat
  second : Nat
  finalReceived : Nat
  finalDrops : Nat

/-- **SG5 gap phase at `cap`**: a raise in the re-arm gap is kernel-lost and not counted in the drop
counter, observed at the public boundary with an attended window and a post-gap affirmative control. -/
private def signalSG5GapPhase (cap : Nat) : IO (Except String SignalGapTrial) :=
  signalWithCarrier fun e carriers => do
    let s ← match ← signalChannelOpen e signalWinch cap with
      | .ok s => pure s
      | .error msg => throw (IO.userError msg)
    let before0 ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 before0 2
    signalStage "SG5" s!"gap{cap}Armed"
    let firstVal ← Std.Mutex.new (none : Option Nat)
    let secondVal ← Std.Mutex.new (none : Option Nat)
    let consumed ← Std.Mutex.new (0 : Nat)
    let raiseRc ← Std.Mutex.new (none : Option UInt32)
    let gapRaised ← SignalEvent.new
    let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal
      (signalGapConsumerBody s firstVal secondVal consumed raiseRc gapRaised)
    let raiser1 ← SignalRaiser.start signalWinch
    let rc1 ← raiser1.fire
    if rc1 != 0 then
      throw (IO.userError s!"npUvRaise({signalWinch}) gap-trial first returned {rc1}")
    let firstSeen ← signalWaitFlag 50000000
      (do return (← firstVal.atomically do pure (← get)).isSome)
    let gapSeen ← signalWaitFlag 50000000 (do return (← SignalEvent.isSet gapRaised))
    if !firstSeen || !gapSeen then
      throw (IO.userError s!"SG5 gap{cap}: the first delivery and gap raise did not complete")
    let first ← match ← firstVal.atomically do pure (← get) with
      | some v => pure v
      | none => throw (IO.userError s!"SG5 gap{cap}: no first delivery value")
    let gapRc ← match ← raiseRc.atomically do pure (← get) with
      | some rc => pure rc
      | none => throw (IO.userError s!"SG5 gap{cap}: no gap raise return code")
    signalStage "SG5" s!"gap{cap}GapRaised"
    let beforeW ← signalPollCount carriers 0
    signalAwaitPollAdvances carriers 0 beforeW 2
    let windowReceived ← s.receivedCount
    let windowDrops ← s.dropCount
    let windowConsumed ← consumed.atomically do pure (← get)
    signalStage "SG5" s!"gap{cap}WindowChecked"
    let raiser2 ← SignalRaiser.start signalWinch
    let rc2 ← raiser2.fire
    if rc2 != 0 then
      throw (IO.userError s!"npUvRaise({signalWinch}) gap-trial final returned {rc2}")
    let gotSecond ← signalAwaitReady carriers 0 100
      (do return (← secondVal.atomically do pure (← get)).isSome)
    if !gotSecond then
      throw (IO.userError s!"SG5 gap{cap}: the post-gap delivery was not received")
    let second ← match ← secondVal.atomically do pure (← get) with
      | some v => pure v
      | none => throw (IO.userError s!"SG5 gap{cap}: no post-gap delivery value")
    let finalReceived ← s.receivedCount
    let finalDrops ← s.dropCount
    signalStage "SG5" s!"gap{cap}Delivered"
    return .ok { cap := cap, first := first, gapRaiseRc := gapRc,
                 windowReceived := windowReceived, windowDrops := windowDrops,
                 windowConsumed := windowConsumed, second := second,
                 finalReceived := finalReceived, finalDrops := finalDrops }

/-- The gap trial's record fields, prefixed `gap<cap>`, with the gap-loss reading (`windowReceived`,
`windowDrops`, `windowConsumed`) kept distinct from the delivered counts. -/
private def signalGapFields (cap : Nat) (t : SignalGapTrial) : List (String × String) :=
  let p := s!"gap{cap}"
  [ (p ++ "Cap", toString t.cap),
    (p ++ "First", toString t.first),
    (p ++ "GapRaiseRc", toString t.gapRaiseRc),
    (p ++ "WindowReceived", toString t.windowReceived),
    (p ++ "WindowDrops", toString t.windowDrops),
    (p ++ "WindowConsumed", toString t.windowConsumed),
    (p ++ "Second", toString t.second),
    (p ++ "FinalReceived", toString t.finalReceived),
    (p ++ "FinalDrops", toString t.finalDrops) ]

/-- **SG5 — bounded-channel wrapper's two documented lies.** The drop-with-counter overflow policy
(capacity 1, 4 raises landing while armed: 1 admitted + 3 wrapped drops, counter reads 3) and the
re-arm-gap loss at capacities 1 and 4 (a raise in the gap is kernel-lost, wrapper received and drop
counters unchanged, and a post-gap raise still delivers). -/
private def signalSG5 : IO UInt32 := do
  signalStage "SG5" "start"
  let overflow ← signalSG5OverflowPhase
  match overflow with
  | .error msg =>
      IO.println s!"signal|case=SG5|failed={msg}"
      return 1
  | .ok overflowFields =>
      let gap1 ← signalSG5GapPhase 1
      match gap1 with
      | .error msg =>
          IO.println s!"signal|case=SG5|failed={msg}"
          return 1
      | .ok trial1 =>
          let gap4 ← signalSG5GapPhase 4
          match gap4 with
          | .error msg =>
              IO.println s!"signal|case=SG5|failed={msg}"
              return 1
          | .ok trial4 =>
              signalStage "SG5" "done"
              let fields := overflowFields ++ signalGapFields 1 trial1 ++ signalGapFields 4 trial4
              IO.println ("record:signal|case=SG5|" ++
                String.intercalate "|" (fields.map fun kv => s!"{kv.1}={kv.2}"))
              return 0
/-! ## UDP datagram contract (`--udp-contract`) — UD1…UD3 -/

/-- Lower-case hexadecimal of a payload's bytes, in order. -/
private def udpHex (bytes : ByteArray) : String := Id.run do
  let digits := "0123456789abcdef".toList.toArray
  let mut out := ""
  for b in bytes.toList do
    let hi := digits[(b.toNat / 16)]!
    let lo := digits[(b.toNat % 16)]!
    out := (out.push hi).push lo
  return out

/-- The host rendering of a socket address for the datagram record. -/
private def udpAddrHost (a : Std.Net.SocketAddress) : String :=
  match a with
  | .v4 x =>
      let o := x.addr.octets
      s!"{o[0]!}.{o[1]!}.{o[2]!}.{o[3]!}"
  | .v6 x =>
      let segs := x.addr.segments.toArray
      String.intercalate ":" (segs.toList.map toString)

/-- The port rendering of a socket address for the datagram record. -/
private def udpAddrPort (a : Std.Net.SocketAddress) : Nat :=
  match a with
  | .v4 x => x.port.toNat
  | .v6 x => x.port.toNat

/-- Keep a record field value free of the record's delimiter and a newline. -/
private def udpField (s : String) : String :=
  (s.replace "|" "/").replace "\n" " "

/-- Run one IO action as an error value so a closed handle's IO refusal is observable in the record. -/
private def udpTryIO {α : Type} (act : IO α) : IO (Except IO.Error α) := do
  try pure (.ok (← act)) catch e => pure (.error e)

/-- **UD1** — a datagram submitted by a bound client arrives at its loopback peer intact, with the sender's
endpoint. The receive is armed before the send is submitted; both handles are closed before the run returns. -/
private def udpContractUD1 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let line ← IO.mkRef ""
  let started ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let payload : ByteArray := "leanin-udp-round-trip".toUTF8
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let receiver ← LeanIn.Net.Udp.«open» (Runtime.loopback 0)
    let sender ← LeanIn.Net.Udp.«open» (Runtime.loopback 0)
    let rAddr ← monadLift (receiver.localAddr : IO Std.Net.SocketAddress)
    let sAddr ← monadLift (sender.localAddr : IO Std.Net.SocketAddress)
    let recvTask ← LeanIn.Task.MonadAsync.spawn (do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
      receiver.recvFrom 64)
    let _ ← Runtime.Leaf.awaitPromiseE hooks started
    sender.sendTo payload rAddr
    let res ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await recvTask)
    match res with
    | .error err =>
        line.set s!"record:udp|case=UD1|failureVoice={udpField (toString err)}"
    | .ok none =>
        line.set "record:udp|case=UD1|recv=none|failureVoice=none"
    | .ok (some d) =>
        line.set s!"record:udp|case=UD1|recv=some|sentPayloadHex={udpHex payload}|sentPayloadLen={payload.size}|payloadHex={udpHex d.payload}|payloadLen={d.payload.size}|srcHost={udpAddrHost d.source}|srcPort={udpAddrPort d.source}|senderHost={udpAddrHost sAddr}|senderPort={udpAddrPort sAddr}|truncated={d.truncated}|datagramSize={d.datagramSize}|failureVoice=none"
    receiver.close
    sender.close
  match ← Runtime.run e program with
  | .error err => IO.println s!"record:udp|case=UD1|failureVoice={udpField (toString err)}"
  | .ok () =>
      let rec ← line.get
      if rec.isEmpty then IO.println "record:udp|case=UD1|failureVoice=missing record"
      else IO.println rec
  return 0

/-- **UD2** — a datagram larger than the receiver's `maxSize` reports truncation honestly: the payload is the
first `maxSize` bytes, `truncated` is true, and `datagramSize` is the sender's actual size. -/
private def udpContractUD2 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let line ← IO.mkRef ""
  let started ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let payload : ByteArray := "0123456789abcdef0123456789abcdef01234567".toUTF8
  let maxSize := 8
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let receiver ← LeanIn.Net.Udp.«open» (Runtime.loopback 0)
    let sender ← LeanIn.Net.Udp.«open» (Runtime.loopback 0)
    let rAddr ← monadLift (receiver.localAddr : IO Std.Net.SocketAddress)
    let sAddr ← monadLift (sender.localAddr : IO Std.Net.SocketAddress)
    let recvTask ← LeanIn.Task.MonadAsync.spawn (do
      monadLift (IO.Promise.resolve ((.ok () : Except IO.Error Unit)) started : BaseIO Unit)
      receiver.recvFrom maxSize)
    let _ ← Runtime.Leaf.awaitPromiseE hooks started
    sender.sendTo payload rAddr
    let res ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await recvTask)
    match res with
    | .error err =>
        line.set s!"record:udp|case=UD2|failureVoice={udpField (toString err)}"
    | .ok none =>
        line.set "record:udp|case=UD2|recv=none|failureVoice=none"
    | .ok (some d) =>
        line.set s!"record:udp|case=UD2|recv=some|sentPayloadHex={udpHex payload}|sentPayloadLen={payload.size}|maxSize={maxSize}|payloadHex={udpHex d.payload}|payloadLen={d.payload.size}|srcHost={udpAddrHost d.source}|srcPort={udpAddrPort d.source}|senderHost={udpAddrHost sAddr}|senderPort={udpAddrPort sAddr}|truncated={d.truncated}|datagramSize={d.datagramSize}|failureVoice=none"
    receiver.close
    sender.close
  match ← Runtime.run e program with
  | .error err => IO.println s!"record:udp|case=UD2|failureVoice={udpField (toString err)}"
  | .ok () =>
      let rec ← line.get
      if rec.isEmpty then IO.println "record:udp|case=UD2|failureVoice=missing record"
      else IO.println rec
  return 0

/-- **UD3** — a closed socket fails loudly. A live send and live `localAddr` on the same handle are the
affirmative control; after `close` settles, `sendTo`, `recvFrom` and `localAddr` each report a typed error whose
voice names the operation and the closed state, and `recvFrom` reports the failure rather than `none`. -/
private def udpContractUD3 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let line ← IO.mkRef ""
  let payload : ByteArray := "live-send".toUTF8
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let sender ← LeanIn.Net.Udp.«open» (Runtime.loopback 0)
    let liveLocal ← monadLift (udpTryIO (sender.localAddr : IO Std.Net.SocketAddress))
    let (liveLocalResult, liveLocalVoice, liveHost, livePort) :=
      match liveLocal with
      | .ok a => ("ok", "none", udpAddrHost a, toString (udpAddrPort a))
      | .error err => ("error", udpField (toString err), "", "0")
    let target ← match liveLocal with
      | .ok a => pure a
      | .error _ => pure (Runtime.loopback 0)
    let liveSend ← try
        let _ ← sender.sendTo payload target
        pure (none : Option IO.Error)
      catch err => pure (some err)
    let (liveSendResult, liveSendVoice) :=
      match liveSend with
      | none => ("ok", "none")
      | some err => ("error", udpField (toString err))
    sender.close
    let closedSend ← try
        let _ ← sender.sendTo payload target
        pure ("ok", (none : Option IO.Error))
      catch err => pure ("error", some err)
    let closedRecv ← try
        match ← sender.recvFrom 64 with
        | some _ => pure ("ok", (none : Option IO.Error))
        | none => pure ("none", (none : Option IO.Error))
      catch err => pure ("error", some err)
    let closedLocal ← monadLift (udpTryIO (sender.localAddr : IO Std.Net.SocketAddress))
    let (localResult, localVoice) :=
      match closedLocal with
      | .ok _ => ("ok", "none")
      | .error err => ("error", udpField (toString err))
    let (sendResult, sendErr) := closedSend
    let (recvResult, recvErr) := closedRecv
    let sendVoice := match sendErr with | some err => udpField (toString err) | none => "none"
    let recvVoice := match recvErr with | some err => udpField (toString err) | none => "none"
    line.set s!"record:udp|case=UD3|liveSendResult={liveSendResult}|liveSendVoice={liveSendVoice}|liveLocalResult={liveLocalResult}|liveLocalVoice={liveLocalVoice}|liveLocalHost={liveHost}|liveLocalPort={livePort}|sendResult={sendResult}|sendVoice={sendVoice}|recvResult={recvResult}|recvVoice={recvVoice}|localResult={localResult}|localVoice={localVoice}|failureVoice=none"
  match ← Runtime.run e program with
  | .error err => IO.println s!"record:udp|case=UD3|failureVoice={udpField (toString err)}"
  | .ok () =>
      let rec ← line.get
      if rec.isEmpty then IO.println "record:udp|case=UD3|failureVoice=missing record"
      else IO.println rec
  return 0

/-! ## Compiled-versus-reference raise pairing -/

/-- The small typed error vocabulary the raise-pair controls use. Constructors are distinct for the
handler-selection, rethrow and close-tail outcomes, plus the ordinary control catch and an operation
failure mapped by `IntoRaise`. -/
inductive VePairError where
  | handlerSelection
  | rethrowInner
  | rethrowOuter
  | closeTail
  | ordinaryCatch
  | operationFailure

instance : LeanIn.Runtime.IntoRaise VePairError where
  ofIOError _ := .operationFailure

instance : LeanIn.Runtime.OutOfRaise VePairError where
  toIOError
    | .handlerSelection => .userError "VePairError.handlerSelection"
    | .rethrowInner => .userError "VePairError.rethrowInner"
    | .rethrowOuter => .userError "VePairError.rethrowOuter"
    | .closeTail => .userError "VePairError.closeTail"
    | .ordinaryCatch => .userError "VePairError.ordinaryCatch"
    | .operationFailure => .userError "VePairError.operationFailure"

/-- The constructor names the trace reports for a terminal typed failure. -/
def vePairErrorName : VePairError → String
  | .handlerSelection => "handlerSelection"
  | .rethrowInner => "rethrowInner"
  | .rethrowOuter => "rethrowOuter"
  | .closeTail => "closeTail"
  | .ordinaryCatch => "ordinaryCatch"
  | .operationFailure => "operationFailure"

/-- Which side of a raise-pair case to run. -/
inductive VePairSide where
  | compiled
  | reference

/-- Parse a `--side` value. -/
def VePairSide.parse? : String → Option VePairSide
  | "compiled" => some .compiled
  | "reference" => some .reference
  | _ => none

/-- The trace recorder shared by both sides: one `vmerrorpair-step` line per recorded label/value and
one arm per line, then one `vmerrorpair-summary` line carrying the count. The side is never printed. -/
structure VePairRecorder where
  caseName : String
  arms : IO.Ref Nat

namespace VePairRecorder

def new (caseName : String) : IO VePairRecorder := do
  pure { caseName := caseName, arms := ← IO.mkRef 0 }

def record (rec : VePairRecorder) (label value : String) : IO Unit := do
  IO.println s!"vmerrorpair-step|case={rec.caseName}|step={label}|value={value}"
  (← IO.getStdout).flush
  rec.arms.modify (· + 1)

def finish (rec : VePairRecorder) : IO Unit := do
  let arms ← rec.arms.get
  IO.println s!"vmerrorpair-summary|case={rec.caseName}|arms={arms}"
  (← IO.getStdout).flush

end VePairRecorder

/-- One scripted in-process effect arm: record its label/value and deliver the value. No network,
process or live clock is reached. -/
def vePairArm (rec : VePairRecorder) (label value : String) : IO String := do
  rec.record label value
  pure value

/-- Compiled handler selection: the inner typed handler observes the constructor while the outer
handler does not run, and the post-try continuation continues. -/
async def vePairHandlerSelection (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : VePairRecorder) : Unit raises VePairError := do
  let _unused := u
  let _outerStart : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (vePairArm rec "outer-start" "begin")))
  let innerGuard : Bool := true
  try
    match innerGuard with
    | true =>
        try
          let _innerBody : String := await (LeanIn.Async.awaitOp push
            (LeanIn.Task.Async.ofIO (vePairArm rec "inner-body" "before-throw")))
          throw VePairError.handlerSelection
        catch e =>
          match e with
          | VePairError.handlerSelection =>
              let _innerCatch : String := await (LeanIn.Async.awaitOp push
                (LeanIn.Task.Async.ofIO (vePairArm rec "inner-catch" "handlerSelection")))
          | _ => throw e
    | false =>
        throw VePairError.operationFailure
    let _afterInner : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (vePairArm rec "after-inner" "continued")))
  catch e =>
    let _outerCatch : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (vePairArm rec "outer-catch" "unexpected")))
  let _afterOuter : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (vePairArm rec "after-outer" "done")))
  return ()

/-- Reference CPS handler selection: ordinary do-notation try/catch over the same scripted arms. -/
def vePairHandlerSelectionRef (u : Unit) (rec : VePairRecorder) : LeanIn.Task.EAsync VePairError Unit := do
  let _unused := u
  let _outerStart : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (vePairArm rec "outer-start" "begin"))
  let innerGuard : Bool := true
  try
    match innerGuard with
    | true =>
        try
          let _innerBody : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (vePairArm rec "inner-body" "before-throw"))
          throw VePairError.handlerSelection
        catch e =>
          match e with
          | VePairError.handlerSelection =>
              let _innerCatch : String ← LeanIn.Task.EAsync.ofAsync
                (LeanIn.Task.Async.ofIO (vePairArm rec "inner-catch" "handlerSelection"))
              pure ()
          | _ => throw e
    | false =>
        throw VePairError.operationFailure
    let _afterInner : String ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.ofIO (vePairArm rec "after-inner" "continued"))
  catch e =>
    let _outerCatch : String ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.ofIO (vePairArm rec "outer-catch" "unexpected"))
  let _afterOuter : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (vePairArm rec "after-outer" "done"))
  return ()

/-- Compiled rethrow: the inner handler throws a different typed constructor that the outer typed
handler catches and matches, then the post-try continuation continues. -/
async def vePairRethrow (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : VePairRecorder) : Unit raises VePairError := do
  let _unused := u
  let _outerStart : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (vePairArm rec "outer-start" "begin")))
  let innerGuard : Bool := true
  try
    match innerGuard with
    | true =>
        try
          let _innerBody : String := await (LeanIn.Async.awaitOp push
            (LeanIn.Task.Async.ofIO (vePairArm rec "inner-body" "before-rethrow")))
          throw VePairError.rethrowInner
        catch e =>
          match e with
          | VePairError.rethrowInner =>
              let _innerCatch : String := await (LeanIn.Async.awaitOp push
                (LeanIn.Task.Async.ofIO (vePairArm rec "inner-catch" "rethrowInner")))
              throw VePairError.rethrowOuter
          | _ => throw e
    | false =>
        throw VePairError.operationFailure
  catch e =>
    match e with
    | VePairError.rethrowOuter =>
        let _outerCatch : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (vePairArm rec "outer-catch" "rethrowOuter")))
    | _ => throw e
  let _afterTry : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (vePairArm rec "after-try" "continued")))
  return ()

/-- Reference CPS rethrow: ordinary do-notation try/catch over the same scripted arms. -/
def vePairRethrowRef (u : Unit) (rec : VePairRecorder) : LeanIn.Task.EAsync VePairError Unit := do
  let _unused := u
  let _outerStart : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (vePairArm rec "outer-start" "begin"))
  let innerGuard : Bool := true
  try
    match innerGuard with
    | true =>
        try
          let _innerBody : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (vePairArm rec "inner-body" "before-rethrow"))
          throw VePairError.rethrowInner
        catch e =>
          match e with
          | VePairError.rethrowInner =>
              let _innerCatch : String ← LeanIn.Task.EAsync.ofAsync
                (LeanIn.Task.Async.ofIO (vePairArm rec "inner-catch" "rethrowInner"))
              throw VePairError.rethrowOuter
          | _ => throw e
    | false =>
        throw VePairError.operationFailure
  catch e =>
    match e with
    | VePairError.rethrowOuter =>
        let _outerCatch : String ← LeanIn.Task.EAsync.ofAsync
          (LeanIn.Task.Async.ofIO (vePairArm rec "outer-catch" "rethrowOuter"))
        pure ()
    | _ => throw e
  let _afterTry : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (vePairArm rec "after-try" "continued"))
  return ()

/-- Compiled close-tail: the ordinary throw/catch control arm fires its catch, then the close tail
throws a typed constructor after `closeRaw`; the enclosing catch would record `catch-fired` if it
were reached. -/
async def vePairCloseTail (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : VePairRecorder) : Unit raises VePairError := do
  try
    let _controlBody : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (vePairArm rec "control-body" "before-throw")))
    throw VePairError.ordinaryCatch
  catch e =>
    match e with
    | VePairError.ordinaryCatch =>
        let _controlCatch : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (vePairArm rec "control-catch" "ordinaryCatch")))
    | _ => throw e
  let _closeStart : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (vePairArm rec "close-start" "begin")))
  try
    let accepted : Bool := await (LeanIn.Runtime.Io.closeRaw c)
    let _closed := accepted
    throw VePairError.closeTail
  catch _ =>
    let _catchFired : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (vePairArm rec "catch-fired" "unexpected")))
    return ()

/-- Reference CPS close-tail: the same ordinary catch control arm, then the tail throw placed
outside any catch handler as its semantic model of close-tail terminality. -/
def vePairCloseTailRef (c : LeanIn.Runtime.Conn) (rec : VePairRecorder) : LeanIn.Task.EAsync VePairError Unit := do
  try
    let _controlBody : String ← LeanIn.Task.EAsync.ofAsync
      (LeanIn.Task.Async.ofIO (vePairArm rec "control-body" "before-throw"))
    throw VePairError.ordinaryCatch
  catch e =>
    match e with
    | VePairError.ordinaryCatch =>
        let _controlCatch : String ← LeanIn.Task.EAsync.ofAsync
          (LeanIn.Task.Async.ofIO (vePairArm rec "control-catch" "ordinaryCatch"))
        pure ()
    | _ => throw e
  let _closeStart : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (vePairArm rec "close-start" "begin"))
  let accepted ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (LeanIn.Runtime.Io.closeRaw c))
  let _closed := accepted
  throw VePairError.closeTail

/-- Run one simple raise-pair case (handler selection or rethrow) on a fresh single-carrier executor. -/
private def runVePairSimple (caseName : String) (side : VePairSide) (rec : VePairRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let outcome ← match caseName, side with
    | "handler-selection", .compiled =>
        LeanIn.Runtime.run e (vePairHandlerSelection () push rec)
    | "handler-selection", .reference =>
        LeanIn.Runtime.run e (vePairHandlerSelectionRef () rec)
    | "rethrow", .compiled =>
        LeanIn.Runtime.run e (vePairRethrow () push rec)
    | "rethrow", .reference =>
        LeanIn.Runtime.run e (vePairRethrowRef () rec)
    | _, _ => throw (IO.userError s!"vm-errors-raise-pair: unknown case {caseName}")
  match outcome with
  | .ok () => pure ()
  | .error err =>
      throw (IO.userError s!"vm-errors-raise-pair: {caseName}: failed with {vePairErrorName err}")

/-- Run the close-tail raise-pair case on a local pipe pair adopted on a fresh carrier loop and
single-carrier executor; both sides record the terminal typed failure through the shared recorder. -/
private def runVePairCloseTail (side : VePairSide) (rec : VePairRecorder) : IO Unit := do
  LeanIn.Runtime.withCarrierLoop fun lp => do
    let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
    let push := LeanIn.Runtime.sharedPush e
    let (left, right) ← LeanIn.Net.Pipe.pair
    let adopted ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Pipe.End.adopt left lp)
    match adopted with
    | .error err =>
        LeanIn.Net.Pipe.End.dispose right
        throw err
    | .ok conn =>
        let outcome ← match side with
          | .compiled => LeanIn.Runtime.runOn lp e (vePairCloseTail conn push rec)
          | .reference => LeanIn.Runtime.runOn lp e (vePairCloseTailRef conn rec)
        LeanIn.Net.Pipe.End.dispose right
        match outcome with
        | .error VePairError.closeTail => rec.record "terminal" "closeTail"
        | .ok () =>
            throw (IO.userError "vm-errors-raise-pair: close-tail: machine completed instead of failing")
        | .error err =>
            rec.record "terminal" (vePairErrorName err)
            throw (IO.userError s!"vm-errors-raise-pair: close-tail: unexpected failure {vePairErrorName err}")

/-- Controls mode `--vm-errors-raise-pair <case> --side <compiled|reference>`: run one compiled or
reference raise-pair case, printing its deterministic trace and arm summary. Unknown or missing
arguments exit 2 with a stderr diagnostic and no trace stdout. -/
def vmErrorsRaisePair (args : List String) : IO UInt32 := do
  let parsed : Option (String × VePairSide) :=
    match args with
    | [caseName, "--side", side] =>
        if ["handler-selection", "rethrow", "close-tail"].contains caseName then
          (VePairSide.parse? side).map (fun pairSide => (caseName, pairSide))
        else none
    | _ => none
  match parsed with
  | none =>
      IO.eprintln "controls --vm-errors-raise-pair <handler-selection|rethrow|close-tail> --side <compiled|reference>"
      (← IO.getStderr).flush
      return 2
  | some (caseName, side) =>
      let rec ← VePairRecorder.new caseName
      match caseName with
      | "close-tail" => runVePairCloseTail side rec
      | _ => runVePairSimple caseName side rec
      rec.finish
      return 0

/-! ## Machine-composition contracts (`--machine-composition <case> --side <compiled|reference>`) -/

/-- The raise vocabulary of the machine-composition contract driver. -/
inductive McSessionError where
  | callbackRefused
  | calleeRefused
  | sessionRefused
  | teardownRefused

instance : LeanIn.Runtime.IntoRaise McSessionError where
  ofIOError _ := .sessionRefused

instance : LeanIn.Runtime.OutOfRaise McSessionError where
  toIOError
    | .callbackRefused => .userError "McSessionError.callbackRefused"
    | .calleeRefused => .userError "McSessionError.calleeRefused"
    | .sessionRefused => .userError "McSessionError.sessionRefused"
    | .teardownRefused => .userError "McSessionError.teardownRefused"

/-- Render a typed failure for a driver diagnostic. -/
def mcErrorName : McSessionError → String
  | .callbackRefused => "callbackRefused"
  | .calleeRefused => "calleeRefused"
  | .sessionRefused => "sessionRefused"
  | .teardownRefused => "teardownRefused"

/-- The deliverable handle value the scripted reap slot may carry. -/
structure McHandle where
  label : String
  deriving Inhabited

/-- Which side of a machine-composition pairing case to run. -/
inductive McPairSide where
  | compiled
  | reference

/-- Parse a `--side` value. -/
def McPairSide.parse? : String → Option McPairSide
  | "compiled" => some .compiled
  | "reference" => some .reference
  | _ => none

/-- The in-process trace recorder shared by both sides: one `mccomposition-step` line per recorded
label/value and one arm per line, then one `mccomposition-summary` line carrying the count. The side
is never printed. -/
structure McRecorder where
  caseName : String
  arms : IO.Ref Nat

namespace McRecorder

def new (caseName : String) : IO McRecorder := do
  pure { caseName := caseName, arms := ← IO.mkRef 0 }

def record (rec : McRecorder) (label value : String) : IO Unit := do
  IO.println s!"mccomposition-step|case={rec.caseName}|step={label}|value={value}"
  (← IO.getStdout).flush
  rec.arms.modify (· + 1)

def finish (rec : McRecorder) : IO Unit := do
  let arms ← rec.arms.get
  IO.println s!"mccomposition-summary|case={rec.caseName}|arms={arms}"
  (← IO.getStdout).flush

end McRecorder

/-- One scripted in-process effect arm: record its label/value and deliver the value. No network,
process or live clock is reached. -/
def mcArm (rec : McRecorder) (label value : String) : IO String := do
  rec.record label value
  pure value

/-- Driver-local public-API join await: `Join` is not machine-awaitable, so a `Task.Async` waits on
`Join.value?`/`Join.onReady` and is passed to `Machine.awaitOp`. -/
def mcJoinAwait {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => do
    match ← LeanIn.Task.Join.value? j with
    | some v => k v ctx
    | none => LeanIn.Task.Join.onReady j ctx k⟩

/-- Compiled Process.reap-shaped host: `callback reap` awaits the publication join, cancels the
internal task on `push`, awaits its settlement, reads the slot, returns on `none` or records the
teardown refusal and throws `McSessionError.teardownRefused` on a delivered handle. -/
async def mcReapHost (c : Unit) (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : McRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback reap : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (mcJoinAwait pubCell))
    match published with
    | some publishedTask =>
        let activeTask : LeanIn.Task.Task Unit := publishedTask
        let _join : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (mcArm rec "join-wait" "published-task")))
        let _cancel : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            LeanIn.Task.Task.cancel activeTask push ()
            mcArm rec "task-cancel" "requested"))
        let _settledValue : Unit := await
          (LeanIn.Async.awaitOp push (mcJoinAwait activeTask.cell))
        let _settled : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (mcArm rec "task-settled" "settled")))
        let handle? : Option McHandle := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            let held ← slot.get
            match held with
            | none =>
                rec.record "slot-read" "none"
                pure none
            | some _ =>
                rec.record "slot-read" "handle"
                pure held))
        match handle? with
        | none =>
            let _returned : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (mcArm rec "reap-return" "clean")))
            return ()
        | some _ =>
            let _teardown : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (mcArm rec "teardown" "refused")))
            throw McSessionError.teardownRefused
    | none =>
        throw McSessionError.sessionRefused
  await (callback reap)
  let _hostDone : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (mcArm rec "host-done" "completed")))
  return ()

/-- Reference CPS Process.reap-shaped body over the same scripted effects and recorder. -/
def mcReapRef (u : Unit) (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : McRecorder) : LeanIn.Task.EAsync McSessionError Unit := do
  let _unit := u
  let published : Option (LeanIn.Task.Task Unit) ← LeanIn.Task.EAsync.ofAsync (mcJoinAwait pubCell)
  match published with
  | some activeTask =>
      let _join : String ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO (mcArm rec "join-wait" "published-task"))
      let _cancel : String ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO do
          LeanIn.Task.Task.cancel activeTask push ()
          mcArm rec "task-cancel" "requested")
      let _settledValue : Unit ← LeanIn.Task.EAsync.ofAsync (mcJoinAwait activeTask.cell)
      let _settled : String ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO (mcArm rec "task-settled" "settled"))
      let handle? : Option McHandle ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO do
          let held ← slot.get
          match held with
          | none =>
              rec.record "slot-read" "none"
              pure none
          | some _ =>
              rec.record "slot-read" "handle"
              pure held)
      match handle? with
      | none =>
          let _returned : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (mcArm rec "reap-return" "clean"))
          let _done : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (mcArm rec "host-done" "completed"))
          pure ()
      | some _ =>
          let _teardown : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (mcArm rec "teardown" "refused"))
          throw McSessionError.teardownRefused
  | none =>
      throw McSessionError.sessionRefused

/-- Scripted publication join, task handle and slot for one reap side. -/
private def mcReapSetup (caseName : String) :
    IO (LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)) × IO.Ref (Option McHandle)) := do
  let taskJoin ← LeanIn.Task.Join.resolved (α := Unit) ()
  let token ← LeanIn.Task.Cancel.new
  let activeTask : LeanIn.Task.Task Unit := ⟨taskJoin, token⟩
  let pubCell ← LeanIn.Task.Join.resolved (α := Option (LeanIn.Task.Task Unit)) (some activeTask)
  let slot ← match caseName with
    | "reap-clean" => IO.mkRef (none : Option McHandle)
    | _ => IO.mkRef (some (McHandle.mk "handle"))
  pure (pubCell, slot)

/-- Run one compiled or reference reap case on a fresh single-carrier executor. -/
private def runMcReap (caseName : String) (side : McPairSide) (rec : McRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let (pubCell, slot) ← mcReapSetup caseName
  let outcome ← match side with
    | .compiled => LeanIn.Runtime.run e (mcReapHost () pubCell slot push rec)
    | .reference => LeanIn.Runtime.run e (mcReapRef () pubCell slot push rec)
  match caseName, outcome with
  | "reap-clean", .ok () => pure ()
  | "reap-clean", .error err =>
      throw (IO.userError s!"machine-composition: reap-clean: failed with {mcErrorName err}")
  | "reap-teardown", .ok () =>
      throw (IO.userError "machine-composition: reap-teardown: completed instead of failing")
  | "reap-teardown", .error err =>
      match err with
      | McSessionError.teardownRefused => rec.record "host-failed" "teardownRefused"
      | _ => throw (IO.userError
          s!"machine-composition: reap-teardown: unexpected failure {mcErrorName err}")
  | _, _ =>
      throw (IO.userError s!"machine-composition: unknown reap case {caseName}")

/-- A same-family callee machine throwing `McSessionError.calleeRefused`. -/
async def mcRaiseCallee (c : Unit) : Unit raises McSessionError := do
  let _unit := c
  throw McSessionError.calleeRefused

/-- A host whose callback throws the enclosing `McSessionError` directly. -/
async def mcRaiseDirectHost (c : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : McRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback failDirect : Unit := do
    throw McSessionError.callbackRefused
  await (callback failDirect)
  let _after : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (mcArm rec "direct-after" "continued")))
  return ()

/-- A host whose callback awaits a same-family callee that throws `calleeRefused`. -/
async def mcRaiseCalleeHost (c : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : McRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback viaCallee : Unit := do
    await (mcRaiseCallee.run ())
    return ()
  await (callback viaCallee)
  let _after : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (mcArm rec "callee-after" "continued")))
  return ()

/-- A clean affirmative-control host whose callback returns and whose continuation runs. -/
async def mcRaiseCleanHost (c : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : McRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback clean : Unit := do
    return ()
  await (callback clean)
  let _after : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (mcArm rec "clean-after-callback" "returned")))
  return ()

/-- Run the three raise-share hosts through the public runner, matching outcomes by constructor. -/
private def runMcRaiseShare (rec : McRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let direct ← LeanIn.Runtime.run e (mcRaiseDirectHost () push rec)
  match direct with
  | .error err =>
      match err with
      | McSessionError.callbackRefused =>
          rec.record "direct-outcome" "error:callbackRefused"
      | _ => throw (IO.userError
          s!"machine-composition: raise-share: direct host failed with {mcErrorName err}")
  | .ok () =>
      throw (IO.userError "machine-composition: raise-share: direct host completed instead of failing")
  let callee ← LeanIn.Runtime.run e (mcRaiseCalleeHost () push rec)
  match callee with
  | .error err =>
      match err with
      | McSessionError.calleeRefused =>
          rec.record "callee-outcome" "error:calleeRefused"
      | _ => throw (IO.userError
          s!"machine-composition: raise-share: callee host failed with {mcErrorName err}")
  | .ok () =>
      throw (IO.userError "machine-composition: raise-share: callee host completed instead of failing")
  let clean ← LeanIn.Runtime.run e (mcRaiseCleanHost () push rec)
  match clean with
  | .ok () => rec.record "clean-outcome" "ok"
  | .error err =>
      throw (IO.userError
        s!"machine-composition: raise-share: clean host failed with {mcErrorName err}")

/-- Compiled acyclic callback-chain host: `callback first` (declared before `second`) awaits
`(callback second)` without naming `seed`; `second` captures `seed`, records its arms and returns it;
`first` resumes with that result, records it and returns one more. -/
async def mcChainHost (c : Unit) (label : String) (seed : Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : McRecorder) : Nat raises McSessionError := do
  let _unit := c
  callback first : Nat := do
    let _start : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (mcArm rec "first-start" label)))
    let n : Nat := await (callback second)
    let _resumed : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (mcArm rec "first-resumed" (toString n))))
    return n + 1
  callback second : Nat := do
    let _start : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (mcArm rec "second-start" "inner")))
    let _seed : String := await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (mcArm rec "second-seed" (toString seed))))
    return seed
  let result : Nat := await (callback first)
  let _done : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (mcArm rec "host-done" (toString result))))
  return result

/-- Reference CPS acyclic callback-chain body over the same scripted effects and recorder. -/
def mcChainRef (u : Unit) (label : String) (seed : Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (rec : McRecorder)
    : LeanIn.Task.EAsync McSessionError Nat := do
  let _unit := u
  let _firstStart : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (mcArm rec "first-start" label))
  let _secondStart : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (mcArm rec "second-start" "inner"))
  let _secondSeed : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (mcArm rec "second-seed" (toString seed)))
  let n : Nat := seed
  let _resumed : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (mcArm rec "first-resumed" (toString n)))
  let result : Nat := n + 1
  let _hostDone : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (mcArm rec "host-done" (toString result)))
  pure result

/-- Run one compiled or reference callback-chain case on a fresh single-carrier executor. -/
private def runMcChain (side : McPairSide) (rec : McRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let outcome ← match side with
    | .compiled => LeanIn.Runtime.run e (mcChainHost () "outer" 7 push rec)
    | .reference => LeanIn.Runtime.run e (mcChainRef () "outer" 7 push rec)
  match outcome with
  | .ok 8 => pure ()
  | .ok other =>
      throw (IO.userError
        s!"machine-composition: callback-chain: returned {other}, expected 8")
  | .error err =>
      throw (IO.userError
        s!"machine-composition: callback-chain: failed with {mcErrorName err}")

/-- Controls mode `--machine-composition <case> --side <compiled|reference>`: run one compiled or
reference machine-composition case, printing its deterministic trace and arm summary. Unknown,
missing or unsupported arguments exit 2 with a stderr diagnostic and no trace stdout. -/
def machineComposition (args : List String) : IO UInt32 := do
  let parsed : Option (String × McPairSide) :=
    match args with
    | [caseName, "--side", side] =>
        let caseAllowed :=
          match caseName with
          | "reap-clean" | "reap-teardown" => true
          | "raise-share" => side == "compiled"
          | "callback-chain" => true
          | _ => false
        if caseAllowed then
          (McPairSide.parse? side).map (fun pairSide => (caseName, pairSide))
        else none
    | _ => none
  match parsed with
  | none =>
      IO.eprintln "controls --machine-composition <reap-clean|reap-teardown|raise-share|callback-chain> --side <compiled|reference>"
      (← IO.getStderr).flush
      return 2
  | some (caseName, side) =>
      let rec ← McRecorder.new caseName
      match caseName with
      | "raise-share" => runMcRaiseShare rec
      | "callback-chain" => runMcChain side rec
      | _ => runMcReap caseName side rec
      rec.finish
      return 0

/-! ## Machine-inlining contracts (`--machine-inlining <case> --side <compiled|reference>`) -/

/-- The in-process trace recorder for the machine-inlining controls: one `mcinlining-step` line per
recorded label/value and one arm per line, then one `mcinlining-summary` line carrying the count. -/
private structure MiRecorder where
  caseName : String
  arms : IO.Ref Nat
  quiet : Bool

private def miRecorderNew (caseName : String) : IO MiRecorder := do
  pure { caseName := caseName, arms := ← IO.mkRef 0, quiet := false }

/-- A recorder whose arms are counted but not printed, used by the measurement arms so timing
does not include trace output. -/
private def miQuietRecorderNew (caseName : String) : IO MiRecorder := do
  pure { caseName := caseName, arms := ← IO.mkRef 0, quiet := true }

private def miRecord (rec : MiRecorder) (label value : String) : IO Unit := do
  unless rec.quiet do
    IO.println s!"mcinlining-step|case={rec.caseName}|step={label}|value={value}"
    (← IO.getStdout).flush
  rec.arms.modify (· + 1)

private def miFinish (rec : MiRecorder) : IO Unit := do
  let arms ← rec.arms.get
  IO.println s!"mcinlining-summary|case={rec.caseName}|arms={arms}"
  (← IO.getStdout).flush

/-- One scripted in-process effect arm for the machine-inlining controls. -/
private def miArm (rec : MiRecorder) (label value : String) : IO String := do
  miRecord rec label value
  pure value

/-- Private Process.reap-shaped two-wrapper host: exactly two independently declared callbacks `reapA`
and `reapB`, each invoked once by its own call site in the host body. -/
private async def miTwoWrapperHost (c : Unit)
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : MiRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback reapA : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (mcJoinAwait pubCell))
    match published with
    | some publishedTask =>
        let activeTask : LeanIn.Task.Task Unit := publishedTask
        let _join : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "join-wait" "published-task")))
        let _cancel : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            LeanIn.Task.Task.cancel activeTask push ()
            miArm rec "task-cancel" "requested"))
        let _settledValue : Unit := await
          (LeanIn.Async.awaitOp push (mcJoinAwait activeTask.cell))
        let _settled : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "task-settled" "settled")))
        let handle? : Option McHandle := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            let held ← slot.get
            match held with
            | none =>
                miRecord rec "slot-read" "none"
                pure none
            | some _ =>
                miRecord rec "slot-read" "handle"
                pure held))
        match handle? with
        | none =>
            let _returned : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "reap-return" "clean")))
            return ()
        | some _ =>
            let _teardown : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "teardown" "refused")))
            throw McSessionError.teardownRefused
    | none =>
        throw McSessionError.sessionRefused
  callback reapB : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (mcJoinAwait pubCell))
    match published with
    | some publishedTask =>
        let activeTask : LeanIn.Task.Task Unit := publishedTask
        let _join : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "join-wait" "published-task")))
        let _cancel : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            LeanIn.Task.Task.cancel activeTask push ()
            miArm rec "task-cancel" "requested"))
        let _settledValue : Unit := await
          (LeanIn.Async.awaitOp push (mcJoinAwait activeTask.cell))
        let _settled : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "task-settled" "settled")))
        let handle? : Option McHandle := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            let held ← slot.get
            match held with
            | none =>
                miRecord rec "slot-read" "none"
                pure none
            | some _ =>
                miRecord rec "slot-read" "handle"
                pure held))
        match handle? with
        | none =>
            let _returned : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "reap-return" "clean")))
            return ()
        | some _ =>
            let _teardown : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "teardown" "refused")))
            throw McSessionError.teardownRefused
    | none =>
        throw McSessionError.sessionRefused
  await (callback reapA)
  let _afterA : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (miArm rec "wrapper-a-done" "returned")))
  await (callback reapB)
  let _hostDone : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (miArm rec "host-done" "completed")))
  return ()

/-- Reference CPS body for one Process.reap-shaped sequence over the same scripted effects. -/
private def miReapRefBody (u : Unit)
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : MiRecorder) : LeanIn.Task.EAsync McSessionError Unit := do
  let _unit := u
  let published : Option (LeanIn.Task.Task Unit) ←
    LeanIn.Task.EAsync.ofAsync (mcJoinAwait pubCell)
  match published with
  | some activeTask =>
      let _join : String ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO (miArm rec "join-wait" "published-task"))
      let _cancel : String ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO do
          LeanIn.Task.Task.cancel activeTask push ()
          miArm rec "task-cancel" "requested")
      let _settledValue : Unit ← LeanIn.Task.EAsync.ofAsync (mcJoinAwait activeTask.cell)
      let _settled : String ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO (miArm rec "task-settled" "settled"))
      let handle? : Option McHandle ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.ofIO do
          let held ← slot.get
          match held with
          | none =>
              miRecord rec "slot-read" "none"
              pure none
          | some _ =>
              miRecord rec "slot-read" "handle"
              pure held)
      match handle? with
      | none =>
          let _returned : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (miArm rec "reap-return" "clean"))
          pure ()
      | some _ =>
          let _teardown : String ← LeanIn.Task.EAsync.ofAsync
            (LeanIn.Task.Async.ofIO (miArm rec "teardown" "refused"))
          throw McSessionError.teardownRefused
  | none =>
      throw McSessionError.sessionRefused

/-- Hand-written reference CPS body for the two-wrapper trace: two reap sequences with a
wrapper-continuation arm between them, then the host completion arm. -/
private def miTwoWrapperRef (u : Unit)
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : MiRecorder) : LeanIn.Task.EAsync McSessionError Unit := do
  let _unit := u
  let _first ← miReapRefBody () pubCell slot push rec
  let _afterA : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (miArm rec "wrapper-a-done" "returned"))
  let _second ← miReapRefBody () pubCell slot push rec
  let _hostDone : String ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.ofIO (miArm rec "host-done" "completed"))
  return ()

/-- Private shared-helper control: one Process.reap-shaped callback declaration invoked at two call sites. -/
private async def miSharedHelperHost (c : Unit)
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : MiRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback reap : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (mcJoinAwait pubCell))
    match published with
    | some publishedTask =>
        let activeTask : LeanIn.Task.Task Unit := publishedTask
        let _join : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "join-wait" "published-task")))
        let _cancel : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            LeanIn.Task.Task.cancel activeTask push ()
            miArm rec "task-cancel" "requested"))
        let _settledValue : Unit := await
          (LeanIn.Async.awaitOp push (mcJoinAwait activeTask.cell))
        let _settled : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "task-settled" "settled")))
        let handle? : Option McHandle := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            let held ← slot.get
            match held with
            | none =>
                miRecord rec "slot-read" "none"
                pure none
            | some _ =>
                miRecord rec "slot-read" "handle"
                pure held))
        match handle? with
        | none =>
            let _returned : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "reap-return" "clean")))
            return ()
        | some _ =>
            let _teardown : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "teardown" "refused")))
            throw McSessionError.teardownRefused
    | none =>
        throw McSessionError.sessionRefused
  await (callback reap)
  let _between : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (miArm rec "shared-between" "returned")))
  await (callback reap)
  let _hostDone : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (miArm rec "host-done" "completed")))
  return ()

/-- Run one two-wrapper compiled or reference case on a fresh single-carrier executor. -/
private def runMiTwoWrapper (teardown : Bool) (side : McPairSide) (rec : MiRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let (pubCell, slot) ← mcReapSetup (if teardown then "reap-teardown" else "reap-clean")
  let outcome ← match side with
    | .compiled => LeanIn.Runtime.run e (miTwoWrapperHost () pubCell slot push rec)
    | .reference => LeanIn.Runtime.run e (miTwoWrapperRef () pubCell slot push rec)
  match teardown, outcome with
  | false, .ok () => pure ()
  | false, .error err =>
      throw (IO.userError s!"machine-inlining: two-wrapper-clean: failed with {mcErrorName err}")
  | true, .ok () =>
      throw (IO.userError "machine-inlining: two-wrapper-teardown: completed instead of failing")
  | true, .error err =>
      match err with
      | McSessionError.teardownRefused => miRecord rec "host-failed" "teardownRefused"
      | _ => throw (IO.userError
          s!"machine-inlining: two-wrapper-teardown: unexpected failure {mcErrorName err}")

/-- Run the compiled shared-helper control on a fresh single-carrier executor with clean slots. -/
private def runMiSharedHelper (side : McPairSide) (rec : MiRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let (pubCell, slot) ← mcReapSetup "reap-clean"
  let outcome ← match side with
    | .compiled => LeanIn.Runtime.run e (miSharedHelperHost () pubCell slot push rec)
    | .reference =>
        throw (IO.userError "machine-inlining: shared-helper has no reference side")
  match outcome with
  | .ok () => pure ()
  | .error err =>
      throw (IO.userError s!"machine-inlining: shared-helper: failed with {mcErrorName err}")

-- The same Process.reap-shaped two-wrapper host compiled with computed inlining disabled, the kept
-- arm paired against `miTwoWrapperHost` in the measurement driver.
set_option LeanIn.Async.computedInlining false in
private async def miTwoWrapperKeptHost (c : Unit)
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option McHandle)) (push : LeanIn.Task.Item → BaseIO Unit)
    (rec : MiRecorder) : Unit raises McSessionError := do
  let _unit := c
  callback reapA : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (mcJoinAwait pubCell))
    match published with
    | some publishedTask =>
        let activeTask : LeanIn.Task.Task Unit := publishedTask
        let _join : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "join-wait" "published-task")))
        let _cancel : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            LeanIn.Task.Task.cancel activeTask push ()
            miArm rec "task-cancel" "requested"))
        let _settledValue : Unit := await
          (LeanIn.Async.awaitOp push (mcJoinAwait activeTask.cell))
        let _settled : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "task-settled" "settled")))
        let handle? : Option McHandle := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            let held ← slot.get
            match held with
            | none =>
                miRecord rec "slot-read" "none"
                pure none
            | some _ =>
                miRecord rec "slot-read" "handle"
                pure held))
        match handle? with
        | none =>
            let _returned : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "reap-return" "clean")))
            return ()
        | some _ =>
            let _teardown : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "teardown" "refused")))
            throw McSessionError.teardownRefused
    | none =>
        throw McSessionError.sessionRefused
  callback reapB : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (mcJoinAwait pubCell))
    match published with
    | some publishedTask =>
        let activeTask : LeanIn.Task.Task Unit := publishedTask
        let _join : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "join-wait" "published-task")))
        let _cancel : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            LeanIn.Task.Task.cancel activeTask push ()
            miArm rec "task-cancel" "requested"))
        let _settledValue : Unit := await
          (LeanIn.Async.awaitOp push (mcJoinAwait activeTask.cell))
        let _settled : String := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO (miArm rec "task-settled" "settled")))
        let handle? : Option McHandle := await (LeanIn.Async.awaitOp push
          (LeanIn.Task.Async.ofIO do
            let held ← slot.get
            match held with
            | none =>
                miRecord rec "slot-read" "none"
                pure none
            | some _ =>
                miRecord rec "slot-read" "handle"
                pure held))
        match handle? with
        | none =>
            let _returned : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "reap-return" "clean")))
            return ()
        | some _ =>
            let _teardown : String := await (LeanIn.Async.awaitOp push
              (LeanIn.Task.Async.ofIO (miArm rec "teardown" "refused")))
            throw McSessionError.teardownRefused
    | none =>
        throw McSessionError.sessionRefused
  await (callback reapA)
  let _afterA : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (miArm rec "wrapper-a-done" "returned")))
  await (callback reapB)
  let _hostDone : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (miArm rec "host-done" "completed")))
  return ()

/-- Exported kept two-suspension callback capturing a large array used only before the first
suspension; the retained capture-lifetime control. -/
async def miCaptureHost (c : Unit) (big : Array Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (steps : IO.Ref Nat) : Unit raises McSessionError := do
  let _unit := c
  callback work : Unit := do
    let before : Nat := big.size
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + before))))
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + 1))))
    return ()
  await (callback work)
  return ()

/-- The small-capture arm of the capture-lifetime measurement: same body shape with a scalar capture. -/
async def miCaptureSmallHost (c : Unit) (small : Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (steps : IO.Ref Nat) : Unit raises McSessionError := do
  let _unit := c
  callback work : Unit := do
    let before : Nat := small
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + before))))
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + 1))))
    return ()
  await (callback work)
  return ()

-- The same large-capture two-suspension host compiled with dead-capture pruning enabled.
set_option LeanIn.Async.pruneDeadCaptures true in
async def miCapturePrunedHost (c : Unit) (big : Array Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (steps : IO.Ref Nat) : Unit raises McSessionError := do
  let _unit := c
  callback work : Unit := do
    let before : Nat := big.size
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + before))))
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + 1))))
    return ()
  await (callback work)
  return ()

/-- Recursion control: the callback uses the capture before its first suspension and its `recurse`
jumps back to state 0, which needs the capture, so later states must retain it under pruning too. -/
async def miCaptureRecurseHost (c : Unit) (big : Array Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (steps : IO.Ref Nat) : Unit raises McSessionError := do
  let _unit := c
  callback poll : Unit := do
    let before : Nat := big.size
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + before))))
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.ofIO (steps.modify (· + 1))))
    if before == 0 then
      recurse
    else
      return ()
  await (callback poll)
  return ()

/-- Private small merge-sweep host: one callback with four sequential suspensions, inlined at the
default bound 0. -/
private async def miSweepSmallInlineHost (c : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises McSessionError := do
  let _unit := c
  callback step : Unit := do
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    return ()
  await (callback step)
  return ()

-- Private small merge-sweep kept arm: positive merge bound 2 keeps the four-state callback.
set_option LeanIn.Async.mergeBound 2 in
private async def miSweepSmallBoundHost (c : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises McSessionError := do
  let _unit := c
  callback step : Unit := do
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    return ()
  await (callback step)
  return ()

/-- Private medium merge-sweep host: one callback with eight sequential suspensions, inlined at the
default bound 0. -/
private async def miSweepMediumInlineHost (c : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises McSessionError := do
  let _unit := c
  callback step : Unit := do
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    return ()
  await (callback step)
  return ()

-- Private medium merge-sweep kept arm: positive merge bound 2 keeps the eight-state callback.
set_option LeanIn.Async.mergeBound 2 in
private async def miSweepMediumBoundHost (c : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises McSessionError := do
  let _unit := c
  callback step : Unit := do
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    return ()
  await (callback step)
  return ()

/-- Private large merge-sweep host: one callback with sixteen sequential suspensions, inlined at the
default bound 0. -/
private async def miSweepLargeInlineHost (c : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises McSessionError := do
  let _unit := c
  callback step : Unit := do
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    return ()
  await (callback step)
  return ()

-- Private large merge-sweep kept arm: positive merge bound 2 keeps the sixteen-state callback.
set_option LeanIn.Async.mergeBound 2 in
private async def miSweepLargeBoundHost (c : Unit)
    (push : LeanIn.Task.Item → BaseIO Unit) : Unit raises McSessionError := do
  let _unit := c
  callback step : Unit := do
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Async.ofIO (pure () : IO Unit)))
    return ()
  await (callback step)
  return ()

/-- Fail a measurement arm loudly when its host did not complete cleanly. -/
private def miExpectOk (what : String) : Except McSessionError Unit → IO Unit
  | .ok () => pure ()
  | .error err => throw (IO.userError s!"machine-inlining: {what}: failed with {mcErrorName err}")

/-- One fresh-executor run of the inlined or kept two-wrapper host, with trace output silenced. -/
private def miTwoWrapperOnce (inlined : Bool) (rec : MiRecorder) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let (pubCell, slot) ← mcReapSetup "reap-clean"
  let act :=
    if inlined then miTwoWrapperHost () pubCell slot push rec
    else miTwoWrapperKeptHost () pubCell slot push rec
  let outcome ← LeanIn.Runtime.run e act
  miExpectOk (if inlined then "bench two-wrapper inlined" else "bench two-wrapper kept") outcome

/-- One fresh-executor run of one merge-sweep shape in its inlined or bound-kept arm. -/
private def miSweepOnce (shape : String) (inlined : Bool) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let act ← match shape, inlined with
    | "merge-small", true => pure (miSweepSmallInlineHost () push)
    | "merge-small", false => pure (miSweepSmallBoundHost () push)
    | "merge-medium", true => pure (miSweepMediumInlineHost () push)
    | "merge-medium", false => pure (miSweepMediumBoundHost () push)
    | "merge-large", true => pure (miSweepLargeInlineHost () push)
    | "merge-large", false => pure (miSweepLargeBoundHost () push)
    | _, _ => throw (IO.userError s!"machine-inlining: unknown sweep shape {shape}")
  let outcome ← LeanIn.Runtime.run e act
  miExpectOk s!"bench {shape} {if inlined then "inlined" else "bound-kept"}" outcome

/-- One fresh-executor run of a capture-lifetime host arm. -/
private def miCaptureArm (which : String) (big : Array Nat) (small : Nat)
    (steps : IO.Ref Nat) : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let push := LeanIn.Runtime.sharedPush e
  let act ← match which with
    | "retained" => pure (miCaptureHost () big push steps)
    | "pruned" => pure (miCapturePrunedHost () big push steps)
    | "small" => pure (miCaptureSmallHost () small push steps)
    | "recurse" => pure (miCaptureRecurseHost () big push steps)
    | _ => throw (IO.userError s!"machine-inlining: unknown capture arm {which}")
  let outcome ← LeanIn.Runtime.run e act
  miExpectOk s!"capture {which}" outcome

/-- Paired interleaved batches: warm both arms, then alternate arm A and arm B per pair
(`A/B/A/B…`), returning each arm's minimum batch elapsed nanoseconds. -/
private def miPairedMin (iterations pairs : Nat) (armA armB : IO Unit) : IO (Nat × Nat) := do
  for _ in List.range 2 do armA
  for _ in List.range 2 do armB
  let mut minA : Nat := 0
  let mut minB : Nat := 0
  for _ in List.range pairs do
    let t0 ← IO.monoNanosNow
    for _ in List.range iterations do armA
    let t1 ← IO.monoNanosNow
    let a := t1 - t0
    let t2 ← IO.monoNanosNow
    for _ in List.range iterations do armB
    let t3 ← IO.monoNanosNow
    let b := t3 - t2
    if minA == 0 || a < minA then minA := a
    if minB == 0 || b < minB then minB := b
  pure (minA, minB)

/-- Print the paired-arm measurement record for one shape: per-arm minima over the stated iteration
count, the paired ratio from those minima, and the host load average before and after the run. -/
private def miBenchShape (shape armAName armBName : String) (iterations pairs : Nat)
    (armA armB : IO Unit) : IO Unit := do
  let loadBefore ← loadAvg
  let (minA, minB) ← miPairedMin iterations pairs armA armB
  let loadAfter ← loadAvg
  let perA := minA / iterations
  let perB := minB / iterations
  let ratio := (perB * 1000) / (max 1 perA)
  IO.println s!"mcinlining-bench|shape={shape}|arm={armAName}|pairs={pairs}|iterations={iterations}|warmupIterations=2|minElapsedNs={minA}|minNsPerOp={perA}|load={loadBefore}"
  IO.println s!"mcinlining-bench|shape={shape}|arm={armBName}|pairs={pairs}|iterations={iterations}|warmupIterations=2|minElapsedNs={minB}|minNsPerOp={perB}|load={loadBefore}"
  IO.println s!"mcinlining-bench-pair|shape={shape}|armA={armAName}|armB={armBName}|armAMinNsPerOp={perA}|armBMinNsPerOp={perB}|ratioBOverApermille={ratio}|pairs={pairs}|iterations={iterations}|loadBefore={loadBefore}|loadAfter={loadAfter}"
  (← IO.getStdout).flush

/-- Parse the bench flags: `--iterations N` and `--pairs P`, both positive, any order. -/
private def miBenchArgsAux (args : List String) (iterations pairs : Nat) :
    Option (Nat × Nat) :=
  match args with
  | [] => some (iterations, pairs)
  | "--iterations" :: v :: rest =>
      match v.toNat? with
      | some n => if n == 0 then none else miBenchArgsAux rest n pairs
      | none => none
  | "--pairs" :: v :: rest =>
      match v.toNat? with
      | some p => if p == 0 then none else miBenchArgsAux rest iterations p
      | none => none
  | _ => none

private def miBenchUsage : IO UInt32 := do
  IO.eprintln "controls --machine-inlining bench [--iterations N] [--pairs P]"
  (← IO.getStderr).flush
  return 2

/-- Measurement mode `--machine-inlining bench`: paired interleaved runtime-cost arms in one
invocation for the two-wrapper inlined/kept hosts, the merge-bound sweep shapes, and the
capture-lifetime retained/pruned arms. Prints deterministic records and exits 0; timing values are
measurements, never assertions, and a host or setup failure exits 2 with a stderr diagnostic. -/
private def miBench (args : List String) : IO UInt32 := do
  match miBenchArgsAux args 10 5 with
  | none => miBenchUsage
  | some (iterations, pairs) =>
      try
        let recIn ← miQuietRecorderNew "bench-two-wrapper-inlined"
        let recKept ← miQuietRecorderNew "bench-two-wrapper-kept"
        miBenchShape "two-wrapper" "inlined" "kept" iterations pairs
          (miTwoWrapperOnce true recIn) (miTwoWrapperOnce false recKept)
        miBenchShape "merge-small" "inlined" "bound-kept" iterations pairs
          (miSweepOnce "merge-small" true) (miSweepOnce "merge-small" false)
        miBenchShape "merge-medium" "inlined" "bound-kept" iterations pairs
          (miSweepOnce "merge-medium" true) (miSweepOnce "merge-medium" false)
        miBenchShape "merge-large" "inlined" "bound-kept" iterations pairs
          (miSweepOnce "merge-large" true) (miSweepOnce "merge-large" false)
        let big : Array Nat := Array.replicate 1024 1
        let small : Nat := 4
        let stepsRetained ← IO.mkRef (0 : Nat)
        let stepsPruned ← IO.mkRef (0 : Nat)
        miBenchShape "capture-prune" "retained" "pruned" iterations pairs
          (miCaptureArm "retained" big small stepsRetained)
          (miCaptureArm "pruned" big small stepsPruned)
        return 0
      catch e =>
        IO.eprintln s!"machine-inlining bench setup failure: {e}"
        (← IO.getStderr).flush
        return 2

/-- Runtime control mode `--machine-inlining capture`: run the capture-lifetime hosts once each on
a fresh single-carrier executor and print deterministic step-sum records. The state-type dumps are
taken by `#print` on the same declarations. -/
private def miCaptureMode : IO UInt32 := do
  try
    let big : Array Nat := Array.replicate 1024 1
    let small : Nat := 4
    let cases : List (String × String × Array Nat × Nat) := [
      ("capture-retained", "retained", big, small),
      ("capture-small", "small", big, small),
      ("capture-pruned", "pruned", big, small),
      ("capture-recurse", "recurse", big, small)]
    for (caseName, arm, bigArg, smallArg) in cases do
      let steps ← IO.mkRef (0 : Nat)
      miCaptureArm arm bigArg smallArg steps
      let total ← steps.get
      IO.println s!"mcinlining-capture|case={caseName}|arm={arm}|steps={total}|outcome=ok"
      (← IO.getStdout).flush
    return 0
  catch e =>
    IO.eprintln s!"machine-inlining capture setup failure: {e}"
    (← IO.getStderr).flush
    return 2

private def miRunUsage : IO UInt32 := do
  IO.eprintln "controls --machine-inlining <two-wrapper-clean|two-wrapper-teardown|shared-helper> --side <compiled|reference> | run <case> --side <compiled|reference> | bench [--iterations N --pairs P] | capture"
  (← IO.getStderr).flush
  return 2

private def miRunCase (caseName side : String) : IO UInt32 := do
  let caseAllowed :=
    match caseName with
    | "two-wrapper-clean" | "two-wrapper-teardown" => true
    | "shared-helper" => side == "compiled"
    | _ => false
  if caseAllowed then
    match McPairSide.parse? side with
    | some pairSide =>
        let rec ← miRecorderNew caseName
        match caseName with
        | "two-wrapper-clean" => runMiTwoWrapper false pairSide rec
        | "two-wrapper-teardown" => runMiTwoWrapper true pairSide rec
        | "shared-helper" => runMiSharedHelper pairSide rec
        | _ => throw (IO.userError s!"machine-inlining: unknown case {caseName}")
        miFinish rec
        return 0
    | none => miRunUsage
  else miRunUsage

/-- Controls mode `--machine-inlining <two-wrapper-clean|two-wrapper-teardown|shared-helper> --side
<compiled|reference> | run <case> --side <compiled|reference> | bench [--iterations N --pairs P] |
capture`: run one compiled or reference machine-inlining control, the paired measurement driver, or
the capture-lifetime controls. Unknown, missing or unsupported arguments exit 2 with a stderr
diagnostic and no trace stdout. -/
def machineInlining (args : List String) : IO UInt32 := do
  match args with
  | "bench" :: rest => miBench rest
  | ["capture"] => miCaptureMode
  | "run" :: [caseName, "--side", side] => miRunCase caseName side
  | [caseName, "--side", side] => miRunCase caseName side
  | _ => miRunUsage

/-! ## Parked-lane attach (`--parked-lane PK1|PK2|PK3|PK4`) -/

private def parkedLaneStage (caseId name : String) : IO Unit := do
  IO.println s!"parkedlane|case={caseId}|stage={name}"
  (← IO.getStdout).flush

private def parkedLaneField (s : String) : String :=
  (s.replace "|" "/").replace "\n" " "

private def parkedLaneNatList (xs : List Nat) : String :=
  String.intercalate "," (xs.map toString)

private def parkedLaneBoolText (b : Bool) : String := if b then "yes" else "no"

private def parkedLaneExitText : Runtime.ParkedLane.Exit Nat → String
  | .done v => s!"done:{v}"
  | .closed => "closed"
  | .cancelled r => s!"cancelled:{parkedLaneField (toString r)}"
  | .failed c => s!"failed:{parkedLaneField (toString c)}"

private def parkedLaneOfferKind {β : Type} : Runtime.ParkedLane.OfferResult β → String
  | .offered _ => "offered"
  | .full => "full"
  | .closed => "closed"

private def parkedLaneRequireOffered {β : Type} (r : Runtime.ParkedLane.OfferResult β)
    (what : String) : Task.EAsync IO.Error (Runtime.ParkedLane.Ticket β) :=
  match r with
  | .offered t => pure t
  | _ => throw (IO.userError s!"{what}: the offer was refused")

private def parkedLaneEntryOf {β : Type}
    (entry : Option (Runtime.ParkedLane.OfferResult β × Bool × Nat)) :
    Option (String × Bool × Nat) :=
  match entry with
  | some (res, released, tid) => some (parkedLaneOfferKind res, released, tid)
  | none => none

private def parkedLaneTicketOfEntry {β : Type} (entry : Option (Runtime.ParkedLane.OfferResult β × Bool × Nat))
    (what : String) : Task.EAsync IO.Error (Runtime.ParkedLane.Ticket β) :=
  match entry with
  | some (.offered t, _, _) => pure t
  | _ => throw (IO.userError s!"{what}: the parked offer did not return a ticket")

private def parkedLaneRequireEntry {β : Type}
    (entry : Option (Runtime.ParkedLane.OfferResult β × Bool × Nat))
    (what : String) : Task.EAsync IO.Error (String × Bool × Nat) :=
  match parkedLaneEntryOf entry with
  | some v => pure v
  | none => throw (IO.userError s!"{what}: no parked-offer result")

/-- Observe an EAsync outcome as an `Except` value instead of short-circuiting the surrounding EAsync. -/
private def parkedLaneObserve {α : Type} (a : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def parkedLaneTicketText (r : Except IO.Error Nat) : String :=
  match r with
  | .ok v => s!"ok:{v}"
  | .error e => s!"error:{parkedLaneField (toString e)}"

private def parkedLaneTicketKind : Except IO.Error Nat → String
  | .ok _ => "ok"
  | .error (.userError _) => "userError"
  | .error _ => "other"

private def parkedLaneStepEnter (state : Std.Mutex (Nat × Nat)) : IO Unit :=
  state.atomically do
    let (active, peak) ← get
    let next := active + 1
    set (next, max peak next)

private def parkedLaneStepLeave (state : Std.Mutex (Nat × Nat)) : IO Unit :=
  state.atomically do
    let (active, peak) ← get
    set ((if active > 0 then active - 1 else 0), peak)

private def parkedLaneNewGate : IO (IO.Promise (Except IO.Error Unit)) :=
  (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))

private def parkedLaneResolve (p : IO.Promise (Except IO.Error Unit)) : IO Unit := do
  IO.Promise.resolve (.ok () : Except IO.Error Unit) p

private def parkedLaneAppendLog (log : Std.Mutex (List (Nat × Nat × Nat))) (entry : Nat × Nat × Nat) :
    IO Unit :=
  log.atomically do set ((← get) ++ [entry])

private def parkedLaneAppendPair (log : Std.Mutex (List (Nat × Nat))) (entry : Nat × Nat) :
    IO Unit :=
  log.atomically do set ((← get) ++ [entry])

private def parkedLaneGet {α : Type} (m : Std.Mutex α) : IO α :=
  m.atomically do return (← get)

private def parkedLaneSet {α : Type} (m : Std.Mutex α) (v : α) : IO Unit :=
  m.atomically do set v

/-- Wait, bounded by rounds, until at least `atLeast` carriers are parked in the executor's own observation.
No clock is read: the bound turns a setup stall into a setup error. -/
private def parkedLaneWaitParked (e : Runtime.Executor 256) (atLeast : Nat) : IO Unit := do
  let mut parked := 0
  let mut rounds := 0
  while parked < atLeast && rounds < 2000000 do
    let (_, pk) ← e.observe
    parked := pk
    rounds := rounds + 1
  if parked < atLeast then
    throw (IO.userError
      s!"controls --parked-lane: no carrier parked within {rounds} rounds")

/-- Start one actor on a chosen worker's pinned lane through the public executor primitive. -/
private def parkedLaneStartOn (e : Runtime.Executor 256) (worker : Nat)
    (prog : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let it := Task.Item.ofIndexed (some cancel)
    (fun i => Runtime.fired cancel e prog
      (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resume v) i)
  match ← LeanIn.Sched.Executor.tryPushPinnedRaw e worker (Task.Item.sendable it).val with
  | .accepted => pure ⟨cell, cancel⟩
  | .refused =>
      throw (IO.userError
        s!"controls --parked-lane: worker {worker}'s pinned lane refused the actor")

/-- **PK1 — repeated park, execute, return, re-arm and typed exit on one lane.** The owner attaches on worker 0's
pinned lane of a metered two-worker executor; an off-lane actor on worker 1 makes the offer that parks while the
capacity-2 home is full. The step records its own tid and per-item input/output and blocks item 1 until released;
item 4 exits `.done 900`. -/
private def parkedLanePK1 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let hooks ← Runtime.Hooks.new
  let line ← IO.mkRef ""
  let stepLog ← Std.Mutex.new ([] : List (Nat × Nat × Nat))
  let stepCounters ← Std.Mutex.new ((0, 0) : Nat × Nat)
  let zeroCapVoice ← Std.Mutex.new (none : Option String)
  let step1Started ← parkedLaneNewGate
  let step1Release ← parkedLaneNewGate
  let offerEntered ← parkedLaneNewGate
  let offerDone ← parkedLaneNewGate
  let offerRef ← Std.Mutex.new (none : Option (Runtime.ParkedLane.OfferResult Nat × Bool × Nat))
  let releaseFlag ← Std.Mutex.new false
  let program : Task.EAsync IO.Error Unit := do
    monadLift (parkedLaneStage "PK1" "start")
    let zeroErr? ← monadLift (show IO (Option String) from do
      try
        let _ ← Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 0
        pure none
      catch err => pure (some (toString err)))
    monadLift (parkedLaneSet zeroCapVoice zeroErr?)
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let ownerTid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
    let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => do
        monadLift (parkedLaneStepEnter stepCounters)
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        let out := a * 10 + 1
        monadLift (parkedLaneAppendLog stepLog (a, out, tid))
        if a == 1 then
          monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) step1Started : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks step1Release
          pure ()
        else pure ()
        monadLift (parkedLaneStepLeave stepCounters)
        if a == 4 then
          return Runtime.ParkedLane.Step.exit out 900
        else
          return Runtime.ParkedLane.Step.continue out
    monadLift (parkedLaneStage "PK1" "attach")
    let lane ← Runtime.ParkedLane.attach h step
    let doubleErr? ← try
        let _ ← Runtime.ParkedLane.attach h step
        pure (none : Option IO.Error)
      catch e => pure (some e)
    let doubleRefused := doubleErr?.isSome
    let doubleAttachKind := match doubleErr? with
      | some (.userError _) => "userError"
      | some _ => "other"
      | none => "none"
    let doubleAttachNamesAttach := match doubleErr? with
      | some e => (toString e).contains "ParkedLane.attach"
      | none => false
    monadLift (parkedLaneStage "PK1" "offer1")
    let r1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 1)
    let t1 ← parkedLaneRequireOffered r1 "PK1 setup: the first offer"
    let _ ← Runtime.Leaf.awaitPromiseE hooks step1Started
    let r2 ← monadLift (Runtime.ParkedLane.Home.tryOffer h 2)
    let t2 ← parkedLaneRequireOffered r2 "PK1 setup: offer 2"
    let r3 ← monadLift (Runtime.ParkedLane.Home.tryOffer h 3)
    let t3 ← parkedLaneRequireOffered r3 "PK1 setup: offer 3"
    let rFull ← monadLift (Runtime.ParkedLane.Home.tryOffer h 4)
    let tryFullText := parkedLaneOfferKind rFull
    monadLift (parkedLaneStage "PK1" "parked-offer")
    let actor : Task.EAsync IO.Error Unit := do
      let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) offerEntered : BaseIO Unit)
      let res ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 4)
      let released ← monadLift (parkedLaneGet releaseFlag)
      monadLift (parkedLaneSet offerRef (some (res, released, tid)))
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) offerDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 actor)
    let _ ← Runtime.Leaf.awaitPromiseE hooks offerEntered
    monadLift (parkedLaneStage "PK1" "fence")
    monadLift (parkedLaneWaitParked e 1)
    monadLift (parkedLaneSet releaseFlag true)
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) step1Release : BaseIO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks offerDone
    let entry ← monadLift (parkedLaneGet offerRef)
    let (parkedOfferText, parkedResumed, offerTid) ← parkedLaneRequireEntry entry "PK1 setup"
    let t4 ← parkedLaneTicketOfEntry entry "PK1 setup: the parked offer"
    monadLift (parkedLaneStage "PK1" "await")
    let v1 ← Runtime.ParkedLane.Ticket.await t1
    let v2 ← Runtime.ParkedLane.Ticket.await t2
    let v3 ← Runtime.ParkedLane.Ticket.await t3
    let v4 ← Runtime.ParkedLane.Ticket.await t4
    let v2again ← Runtime.ParkedLane.Ticket.await t2
    let ex1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let ex2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let logs : List (Nat × Nat × Nat) ← monadLift (parkedLaneGet stepLog)
    let inputs := logs.map (fun r => r.1)
    let outs := logs.map (fun r => r.2.1)
    let tids := logs.map (fun r => r.2.2)
    let outOf (a : Nat) : Option Nat := (logs.find? (fun r => r.1 == a)).map (fun r => r.2.1)
    let ticketsMatch := outOf 1 == some v1 && outOf 2 == some v2 &&
      outOf 3 == some v3 && outOf 4 == some v4
    let allOnOwner := tids.all (fun t => t == ownerTid)
    let stepCounterState : Nat × Nat ← monadLift (parkedLaneGet stepCounters)
    let maxConcurrentSteps := stepCounterState.2
    let zeroVoice : Option String ← monadLift (parkedLaneGet zeroCapVoice)
    let zeroText := zeroVoice.getD ""
    let zeroRefused := !zeroText.isEmpty
    let zeroNamesCap := zeroText.contains "capacity 0"
    let lineText :=
      s!"record:parkedlane|case=PK1|capacity=2|cycles=4" ++
      s!"|zeroCapacityRefused={parkedLaneBoolText zeroRefused}" ++
      s!"|zeroCapacityNamesCapacity={parkedLaneBoolText zeroNamesCap}" ++
      s!"|doubleAttachRefused={parkedLaneBoolText doubleRefused}" ++
      s!"|doubleAttachKind={doubleAttachKind}|doubleAttachNamesAttach={parkedLaneBoolText doubleAttachNamesAttach}" ++
      s!"|maxConcurrentSteps={maxConcurrentSteps}" ++
      s!"|stepInputs={parkedLaneNatList inputs}|stepValues={parkedLaneNatList outs}" ++
      s!"|stepTids={parkedLaneNatList tids}|ownerTid={ownerTid}" ++
      s!"|allStepTidsOwner={parkedLaneBoolText allOnOwner}" ++
      s!"|offerTid={offerTid}|offerOffLane={parkedLaneBoolText (offerTid != ownerTid)}" ++
      s!"|tryFull={tryFullText}|parkedOffer={parkedOfferText}" ++
      s!"|parkedOfferResumedAfterRoom={parkedLaneBoolText parkedResumed}" ++
      s!"|ticketValues={v1},{v2},{v3},{v4}|ticketsMatch={parkedLaneBoolText ticketsMatch}" ++
      s!"|ticketRepeat={v2again}|ticketRepeatSame={parkedLaneBoolText (v2again == v2)}" ++
      s!"|exit={parkedLaneExitText ex1}|exitAgain={parkedLaneExitText ex2}" ++
      s!"|exitSame={parkedLaneBoolText (parkedLaneExitText ex1 == parkedLaneExitText ex2)}"
    monadLift (show IO Unit from line.set lineText)
    monadLift (parkedLaneStage "PK1" "record")
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"parkedlane|case=PK1|setupError=carrier join: {parkedLaneField je}"
      return 2
  | none, .ok () =>
      IO.println (← line.get)
      return 0
  | none, .error err =>
      IO.println s!"parkedlane|case=PK1|setupError={parkedLaneField err}"
      return 2

/-- **PK3 — close drain, cancellation typed exit, and exactly-once ticket settlement.** Phase 1 closes a full
capacity-2 home with a parked off-lane offerer and accepted items, drains the accepted items, and exits `.closed`.
Phase 2 gate-parks an in-flight step, has an off-lane canceller call `Home.cancel` with a supplied reason, observes
the step's stop handle, the parked offerer/new offer `.closed`, the cancellation error on every ticket, the
in-flight cleanup count, and the `.cancelled reason` exit. -/
private def parkedLanePK3 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let hooks ← Runtime.Hooks.new
  let line ← IO.mkRef ""
  -- phase 1: close drain
  let closeLog ← Std.Mutex.new ([] : List (Nat × Nat × Nat))
  let closeStarted ← parkedLaneNewGate
  let closeRelease ← parkedLaneNewGate
  let closeOfferEntered ← parkedLaneNewGate
  let closeOfferDone ← parkedLaneNewGate
  let closeOfferRef ← Std.Mutex.new (none : Option (Runtime.ParkedLane.OfferResult Nat × Bool × Nat))
  let closeCalled ← Std.Mutex.new false
  -- phase 2: cancellation
  let cancelLog ← Std.Mutex.new ([] : List (Nat × Nat × Nat))
  let cancelStarted ← parkedLaneNewGate
  let cancelStopSeen ← Std.Mutex.new false
  let cancelReleaseGate ← parkedLaneNewGate
  let cancelOfferEntered ← parkedLaneNewGate
  let cancelOfferDone ← parkedLaneNewGate
  let cancelGo ← parkedLaneNewGate
  let cancelDone ← parkedLaneNewGate
  let cancelOfferRef ← Std.Mutex.new (none : Option (Runtime.ParkedLane.OfferResult Nat × Bool × Nat))
  let cancelCalled ← Std.Mutex.new false
  let cleanups ← IO.mkRef (0 : Nat)
  let program : Task.EAsync IO.Error Unit := do
    monadLift (parkedLaneStage "PK3" "phase1-start")
    let closeStep : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => do
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        let out := a * 100 + 1
        monadLift (parkedLaneAppendLog closeLog (a, out, tid))
        if a == 1 then
          monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) closeStarted : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks closeRelease
          pure ()
        else pure ()
        return Runtime.ParkedLane.Step.continue out
    let hClose ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let laneClose ← Runtime.ParkedLane.attach hClose closeStep
    monadLift (parkedLaneStage "PK3" "phase1-offer")
    let r1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer hClose 1)
    let c1 ← parkedLaneRequireOffered r1 "PK3 phase1 setup: offer 1"
    let _ ← Runtime.Leaf.awaitPromiseE hooks closeStarted
    let r2 ← monadLift (Runtime.ParkedLane.Home.tryOffer hClose 2)
    let c2 ← parkedLaneRequireOffered r2 "PK3 phase1 setup: offer 2"
    let r3 ← monadLift (Runtime.ParkedLane.Home.tryOffer hClose 3)
    let c3 ← parkedLaneRequireOffered r3 "PK3 phase1 setup: offer 3"
    let closeFull ← monadLift (Runtime.ParkedLane.Home.tryOffer hClose 4)
    let closeTryFull := parkedLaneOfferKind closeFull
    let closeActor : Task.EAsync IO.Error Unit := do
      let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) closeOfferEntered : BaseIO Unit)
      let res ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer hClose 4)
      let called ← monadLift (parkedLaneGet closeCalled)
      monadLift (parkedLaneSet closeOfferRef (some (res, called, tid)))
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) closeOfferDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 closeActor)
    let _ ← Runtime.Leaf.awaitPromiseE hooks closeOfferEntered
    monadLift (parkedLaneWaitParked e 1)
    monadLift (parkedLaneSet closeCalled true)
    monadLift (parkedLaneStage "PK3" "phase1-close")
    monadLift (Runtime.ParkedLane.Home.close hClose)
    let _ ← Runtime.Leaf.awaitPromiseE hooks closeOfferDone
    let closeEntry ← monadLift (parkedLaneGet closeOfferRef)
    let (closeParkedOffer, closeResumed, closeOfferTid) ←
      parkedLaneRequireEntry closeEntry "PK3 phase1 setup"
    let closeNewOffer ← monadLift (Runtime.ParkedLane.Home.tryOffer hClose 5)
    let closeNewOfferText := parkedLaneOfferKind closeNewOffer
    monadLift (parkedLaneResolve closeRelease)
    let cv1 ← Runtime.ParkedLane.Ticket.await c1
    let cv2 ← Runtime.ParkedLane.Ticket.await c2
    let cv3 ← Runtime.ParkedLane.Ticket.await c3
    let cv2again ← Runtime.ParkedLane.Ticket.await c2
    let cex1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit laneClose)
    let cex2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit laneClose)
    let closeLogs : List (Nat × Nat × Nat) ← monadLift (parkedLaneGet closeLog)
    let closeInputs := closeLogs.map (fun r => r.1)
    let closeOuts := closeLogs.map (fun r => r.2.1)
    let closeTids := closeLogs.map (fun r => r.2.2)
    let ownerTid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
    let closeOutOf (a : Nat) : Option Nat :=
      (closeLogs.find? (fun r => r.1 == a)).map (fun r => r.2.1)
    let closeTicketsMatch := closeOutOf 1 == some cv1 && closeOutOf 2 == some cv2 &&
      closeOutOf 3 == some cv3
    let closeAllOwner := closeTids.all (fun t => t == ownerTid)
    let closeFields :=
      s!"record:parkedlane|case=PK3|closeCapacity=2" ++
      s!"|ownerTid={ownerTid}" ++
      s!"|closeTryFull={closeTryFull}" ++
      s!"|closeParkedOffer={closeParkedOffer}" ++
      s!"|closeParkedResumedAfterClose={parkedLaneBoolText closeResumed}" ++
      s!"|closeNewOffer={closeNewOfferText}" ++
      s!"|closeStepInputs={parkedLaneNatList closeInputs}" ++
      s!"|closeStepValues={parkedLaneNatList closeOuts}" ++
      s!"|closeStepTids={parkedLaneNatList closeTids}|closeOfferTid={closeOfferTid}" ++
      s!"|closeTicketValues={cv1},{cv2},{cv3}" ++
      s!"|closeTicketsMatch={parkedLaneBoolText closeTicketsMatch}" ++
      s!"|closeTicketRepeat={cv2again}|closeTicketRepeatSame={parkedLaneBoolText (cv2again == cv2)}" ++
      s!"|closeAllStepTidsOwner={parkedLaneBoolText closeAllOwner}" ++
      s!"|closeOfferOffLane={parkedLaneBoolText (closeOfferTid != ownerTid)}" ++
      s!"|closeExit={parkedLaneExitText cex1}|closeExitAgain={parkedLaneExitText cex2}" ++
      s!"|closeExitSame={parkedLaneBoolText (parkedLaneExitText cex1 == parkedLaneExitText cex2)}"

    monadLift (parkedLaneStage "PK3" "phase2-start")
    let cancelCore : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun stop a => do
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        let out := a * 100 + 1
        monadLift (parkedLaneAppendLog cancelLog (a, out, tid))
        if a == 10 then
          monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cancelStarted : BaseIO Unit)
          let _ ← Task.MonadAsync.spawn (show Task.EAsync IO.Error Unit from do
            let _ ← Task.EAsync.ofAsync (Task.Async.await stop)
            monadLift (parkedLaneSet cancelStopSeen true))
          let _ ← Runtime.Leaf.awaitPromiseE hooks cancelReleaseGate
          pure ()
        else pure ()
        return Runtime.ParkedLane.Step.continue out
    let cancelStep : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun stop a =>
        Task.Async.«finally» (cancelCore stop a)
          (Task.Async.ofIO (cleanups.modify (· + 1)))
    let hCancel ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let laneCancel ← Runtime.ParkedLane.attach hCancel cancelStep
    monadLift (parkedLaneStage "PK3" "phase2-offer")
    let r10 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer hCancel 10)
    let d10 ← parkedLaneRequireOffered r10 "PK3 phase2 setup: offer 10"
    let _ ← Runtime.Leaf.awaitPromiseE hooks cancelStarted
    let r11 ← monadLift (Runtime.ParkedLane.Home.tryOffer hCancel 11)
    let d11 ← parkedLaneRequireOffered r11 "PK3 phase2 setup: offer 11"
    let r12 ← monadLift (Runtime.ParkedLane.Home.tryOffer hCancel 12)
    let d12 ← parkedLaneRequireOffered r12 "PK3 phase2 setup: offer 12"
    let cancelFull ← monadLift (Runtime.ParkedLane.Home.tryOffer hCancel 13)
    let cancelTryFull := parkedLaneOfferKind cancelFull
    let cancelOfferActor : Task.EAsync IO.Error Unit := do
      let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cancelOfferEntered : BaseIO Unit)
      let res ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer hCancel 13)
      let called ← monadLift (parkedLaneGet cancelCalled)
      monadLift (parkedLaneSet cancelOfferRef (some (res, called, tid)))
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cancelOfferDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 cancelOfferActor)
    let _ ← Runtime.Leaf.awaitPromiseE hooks cancelOfferEntered
    monadLift (parkedLaneWaitParked e 1)
    let cancelReason : IO.Error := .userError "pk3-cancel-reason"
    let canceller : Task.EAsync IO.Error Unit := do
      let _ ← Runtime.Leaf.awaitPromiseE hooks cancelGo
      monadLift (parkedLaneSet cancelCalled true)
      monadLift (Runtime.ParkedLane.Home.cancel hCancel cancelReason)
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cancelDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 canceller)
    monadLift (parkedLaneStage "PK3" "phase2-cancel")
    monadLift (parkedLaneResolve cancelGo)
    let _ ← Runtime.Leaf.awaitPromiseE hooks cancelDone
    let cancelNewOffer ← monadLift (Runtime.ParkedLane.Home.tryOffer hCancel 14)
    let cancelNewOfferText := parkedLaneOfferKind cancelNewOffer
    monadLift (parkedLaneResolve cancelReleaseGate)
    let _ ← Runtime.Leaf.awaitPromiseE hooks cancelOfferDone
    let cancelEntry ← monadLift (parkedLaneGet cancelOfferRef)
    let (cancelParkedOffer, cancelResumed, cancelOfferTid) ←
      parkedLaneRequireEntry cancelEntry "PK3 phase2 setup"
    let t10 ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await d10)
    let t11 ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await d11)
    let t12 ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await d12)
    let t10again ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await d10)
    let t11again ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await d11)
    let xex1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit laneCancel)
    let xex2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit laneCancel)
    -- The stop watcher item (when the stop handle resolved) is queued on the captured pinned lane before the
    -- in-flight child cancellation and the loop exit, so awaiting the exit is the deterministic order point:
    -- a resolved stop has run its watcher cell by here, and an unreached stop reads false instead of hanging.
    let stopObservedNow ← monadLift (parkedLaneGet cancelStopSeen)
    let cleanupCount ← monadLift (show IO Nat from cleanups.get)
    let cancelLogs : List (Nat × Nat × Nat) ← monadLift (parkedLaneGet cancelLog)
    let cancelInputs := cancelLogs.map (fun r => r.1)
    let cancelOuts := cancelLogs.map (fun r => r.2.1)
    let cancelTids := cancelLogs.map (fun r => r.2.2)
    let cancelAllOwner := cancelTids.all (fun t => t == ownerTid)
    let t10Text := parkedLaneTicketText t10
    let t11Text := parkedLaneTicketText t11
    let t12Text := parkedLaneTicketText t12
    let xex1Text := parkedLaneExitText xex1
    let cancelFields :=
      s!"|cancelCapacity=2|cancelTryFull={cancelTryFull}" ++
      s!"|cancelParkedOffer={cancelParkedOffer}" ++
      s!"|cancelParkedResumedAfterCancel={parkedLaneBoolText cancelResumed}" ++
      s!"|cancelNewOffer={cancelNewOfferText}" ++
      s!"|cancelReasonObserved={parkedLaneBoolText (xex1Text.contains "pk3-cancel-reason")}" ++
      s!"|cancelStopObserved={parkedLaneBoolText stopObservedNow}" ++
      s!"|cancelStepInputs={parkedLaneNatList cancelInputs}" ++
      s!"|cancelStepValues={parkedLaneNatList cancelOuts}" ++
      s!"|cancelStepTids={parkedLaneNatList cancelTids}|cancelOfferTid={cancelOfferTid}" ++
      s!"|cancelInFlightTicket={t10Text}|cancelInFlightTicketKind={parkedLaneTicketKind t10}" ++
      s!"|cancelInFlightTicketAgain={parkedLaneTicketText t10again}" ++
      s!"|cancelInFlightTicketSame={parkedLaneBoolText (t10Text == parkedLaneTicketText t10again)}" ++
      s!"|cancelPendingTicket={t11Text}|cancelPendingTicketKind={parkedLaneTicketKind t11}" ++
      s!"|cancelPendingTicketAgain={parkedLaneTicketText t11again}" ++
      s!"|cancelPendingTicketSame={parkedLaneBoolText (t11Text == parkedLaneTicketText t11again)}" ++
      s!"|cancelSecondPendingTicket={t12Text}" ++
      s!"|cancelSecondPendingTicketKind={parkedLaneTicketKind t12}" ++
      s!"|cancelCleanupCount={cleanupCount}" ++
      s!"|cancelAllStepTidsOwner={parkedLaneBoolText cancelAllOwner}" ++
      s!"|cancelOfferOffLane={parkedLaneBoolText (cancelOfferTid != ownerTid)}" ++
      s!"|cancelExit={xex1Text}|cancelExitAgain={parkedLaneExitText xex2}" ++
      s!"|cancelExitSame={parkedLaneBoolText (xex1Text == parkedLaneExitText xex2)}"
    monadLift (show IO Unit from line.set (closeFields ++ cancelFields))
    monadLift (parkedLaneStage "PK3" "record")
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"parkedlane|case=PK3|setupError=carrier join: {parkedLaneField je}"
      return 2
  | none, .ok () =>
      IO.println (← line.get)
      return 0
  | none, .error err =>
      IO.println s!"parkedlane|case=PK3|setupError={parkedLaneField err}"
      return 2

private def parkedLaneCapture {ε α : Type} (a : Task.EAsync ε α) :
    Task.EAsync IO.Error (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def parkedLaneNetKind : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def parkedLaneNetDetail : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m => m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => m

private def parkedLaneNetOutcomeKind {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _ => "ok"
  | .error e => parkedLaneNetKind e

private def parkedLaneNetOutcomeDetail {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _ => "ok"
  | .error e => parkedLaneField (parkedLaneNetDetail e)

private def parkedLaneIOErrorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def parkedLaneConnectFailureText : LeanIn.Runtime.Io.ConnectFailure → String
  | .timedOut => "timedOut"
  | .failed m => s!"failed:{parkedLaneField m}"
  | .local m => s!"local:{parkedLaneField m}"

private def parkedLaneIOErrorKindOf {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error e => parkedLaneIOErrorKind e

private def parkedLaneIOErrorNamesAttach {α : Type} : Except IO.Error α → Bool
  | .ok _ => false
  | .error e => (toString e).contains "ParkedLane.attach"

private def parkedLaneCurrentCtx : Task.Async Task.Ctx :=
  ⟨fun k ctx => k ctx ctx⟩

private def parkedLaneRunInCtx {α : Type} (runCtx : Task.Ctx) (a : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k outerCtx => a.step (fun r _ => k (.ok r) outerCtx) runCtx⟩

private def parkedLaneNeverStop : IO (Task.Task Unit) := do
  let cell ← Task.Join.new
  let token ← Task.Cancel.new
  return ⟨cell, token⟩

/-- Wait for a unit gate, delivering the continuation on the waiter's own local route so a resolver actor
started on worker 1 resumes there rather than competing for the shared inject. -/
private def parkedLaneAwaitGateLocal (p : IO.Promise (Except IO.Error Unit)) : Task.Async Unit :=
  ⟨fun k ctx => do
    let _ ← BaseIO.bindTask (Std.Async.AsyncTask.ofPromise p) (fun r => do
      match r with
      | .ok () => ctx.resume (Task.Item.ofDeferred ctx (k ()))
      | .error e => panic! s!"parkedLaneAwaitGateLocal: {e}"
      return _root_.Task.pure ())
    pure ()⟩

private structure ParkedLanePk2Step where
  cmd : Nat
  value : Nat
  tid : Nat
  kind : String
  text : String

private def parkedLanePk2Append (log : Std.Mutex (List ParkedLanePk2Step))
    (entry : ParkedLanePk2Step) : IO Unit :=
  log.atomically do set ((← get) ++ [entry])

/-- **PK2 — one-read-at-a-time and captured-route owner checks through the attach loop.** The owner loop runs on
worker 0 over a `Tcp.PinnedClient` to a same-host loopback peer. A second worker-0 computation issues a
concurrent read while the first is parked; a worker-1 actor and a second executor's worker-0 actor issue handle
reads; unbound/forged/foreign/double Task-level attach and a Pinned-body `Pinned.attachLane` owner attach are
observed. No external network, no live-clock assertion; the peer's bytes are released by one-shot promises. -/
private def parkedLanePK2 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers1 ← Runtime.startCarriersFrom e 1 1
  let e2 ← Runtime.Executor.newMetered 256 1
  let carriers2 ← Runtime.startCarriers e2 1
  let listener ← Runtime.Listener.bind (Runtime.loopback 0)
  let addr ← Runtime.Listener.sockName listener
  let peerHooks ← Runtime.Hooks.new
  let ownerHooks ← Runtime.Hooks.new
  let peerE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let payload1 : ByteArray := "pk2-first-read".toUTF8
  let payload2 : ByteArray := "pk2-next-read".toUTF8
  let peerAccepted ← parkedLaneNewGate
  let peerGate1 ← parkedLaneNewGate
  let peerGate2 ← parkedLaneNewGate
  let peerCloseGate ← parkedLaneNewGate
  let peer2Accepted ← parkedLaneNewGate
  let peer2Gate ← parkedLaneNewGate
  let peer2Done ← parkedLaneNewGate
  let peerProg : Task.EAsync IO.Error Unit := do
    let c ← Runtime.Listener.accept listener peerHooks
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) peerAccepted : BaseIO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE peerHooks peerGate1
    let _ ← Runtime.Conn.send c peerHooks payload1
    let _ ← Runtime.Leaf.awaitPromiseE peerHooks peerGate2
    let _ ← Runtime.Conn.send c peerHooks payload2
    let _ ← Runtime.Leaf.awaitPromiseE peerHooks peerCloseGate
    let _ ← (try Runtime.Conn.shutdown c peerHooks catch _ => pure ())
    let c2 ← Runtime.Listener.accept listener peerHooks
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) peer2Accepted : BaseIO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE peerHooks peer2Gate
    let _ ← (try Runtime.Conn.shutdown c2 peerHooks catch _ => pure ())
    monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) peer2Done : BaseIO Unit)
  let peerTask ← IO.asTask (Runtime.run peerE peerProg) _root_.Task.Priority.dedicated
  let line ← IO.mkRef ""
  let stepLog ← Std.Mutex.new ([] : List ParkedLanePk2Step)
  let stepCounters ← Std.Mutex.new ((0, 0) : Nat × Nat)
  let secondReadRef ← Std.Mutex.new (none : Option (String × String × Nat))
  let foreignWorkerRef ← Std.Mutex.new (none : Option (String × String × Nat))
  let foreignExecRef ← Std.Mutex.new (none : Option (String × String × Nat))
  let unboundAttachRef ← Std.Mutex.new (none : Option (String × Bool))
  let forgedAttachRef ← Std.Mutex.new (none : Option (String × Bool))
  let foreignAttachRef ← Std.Mutex.new (none : Option (String × Bool))
  let doubleAttachRef ← Std.Mutex.new (none : Option (String × Bool))
  let pinnedStepLog ← Std.Mutex.new ([] : List (Nat × Nat × Nat))
  let pinnedResumeRef ← Std.Mutex.new (none : Option Nat)
  let pinnedAtAwait ← parkedLaneNewGate
  let pinnedResolveGo ← parkedLaneNewGate
  let read1Gate ← parkedLaneNewGate
  let secondDone ← parkedLaneNewGate
  let foreignWorkerDone ← parkedLaneNewGate
  let foreignExecDone ← parkedLaneNewGate
  let program : Task.EAsync IO.Error Unit := do
    monadLift (parkedLaneStage "PK2" "connect")
    let pcRes ← parkedLaneCapture (LeanIn.Net.Tcp.PinnedClient.connect addr)
    let pc ← match pcRes with
      | .ok pc => pure pc
      | .error err =>
          throw (IO.userError
            s!"PK2 setup: connect failed: {parkedLaneNetKind err}: {parkedLaneNetDetail err}")
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks peerAccepted
    let ownerTid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
    let clock := Runtime.Clock.live ownerHooks
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun stop cmd => do
        monadLift (parkedLaneStepEnter stepCounters)
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        if cmd == 1 then
          monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) read1Gate : BaseIO Unit)
        let r ← parkedLaneCapture
          (LeanIn.Net.Tcp.PinnedClient.recv? pc ownerHooks clock stop none)
        let (kind, len, text) :=
          match r with
          | .ok (some (some bytes)) =>
              ("data", bytes.size, parkedLaneField (String.fromUTF8! bytes))
          | .ok (some none) => ("eof", 0, "")
          | .ok none => ("stop", 0, "")
          | .error err => (parkedLaneNetKind err, 0, parkedLaneField (parkedLaneNetDetail err))
        monadLift (parkedLanePk2Append stepLog ⟨cmd, len, tid, kind, text⟩)
        monadLift (parkedLaneStepLeave stepCounters)
        return Runtime.ParkedLane.Step.continue len
    monadLift (parkedLaneStage "PK2" "attach")
    let lane ← Runtime.ParkedLane.attach h step
    let offer1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 1)
    let t1 ← parkedLaneRequireOffered offer1 "PK2 setup: offer 1"
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks read1Gate
    monadLift (parkedLaneStage "PK2" "first-read-parked")
    let secondProg : Task.EAsync IO.Error Unit := do
      let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
      let stop ← monadLift parkedLaneNeverStop
      let r ← parkedLaneCapture
        (LeanIn.Net.Tcp.PinnedClient.recv? pc ownerHooks clock stop none)
      monadLift (parkedLaneSet secondReadRef
        (some (parkedLaneNetOutcomeKind r, parkedLaneNetOutcomeDetail r, tid)))
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) secondDone : BaseIO Unit)
    let _ ← monadLift (Runtime.Spawn.spawnCallerLane e secondProg)
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks secondDone
    let foreignWorkerActor : Task.EAsync IO.Error Unit := do
      let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
      let stop ← monadLift parkedLaneNeverStop
      let r ← parkedLaneCapture
        (LeanIn.Net.Tcp.PinnedClient.recv? pc ownerHooks clock stop none)
      monadLift (parkedLaneSet foreignWorkerRef
        (some (parkedLaneNetOutcomeKind r, parkedLaneNetOutcomeDetail r, tid)))
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) foreignWorkerDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 foreignWorkerActor)
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks foreignWorkerDone
    let foreignExecActor : Task.EAsync IO.Error Unit := do
      let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
      let stop ← monadLift parkedLaneNeverStop
      let r ← parkedLaneCapture
        (LeanIn.Net.Tcp.PinnedClient.recv? pc ownerHooks clock stop none)
      monadLift (parkedLaneSet foreignExecRef
        (some (parkedLaneNetOutcomeKind r, parkedLaneNetOutcomeDetail r, tid)))
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) foreignExecDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e2 0 foreignExecActor)
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks foreignExecDone
    monadLift (parkedLaneStage "PK2" "attach-controls")
    let ownerCtx ← Task.EAsync.ofAsync parkedLaneCurrentCtx
    monadLift (parkedLaneStage "PK2" "ctx-captured")
    let idStep : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => pure (Runtime.ParkedLane.Step.continue a)
    let hU ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let unboundToken ← monadLift Task.Cancel.new
    let unboundCtx : Task.Ctx :=
      { Task.Ctx.unbound unboundToken (fun _ => pure ()) with worker := 0, workerKnown := true }
    let rU ← parkedLaneRunInCtx unboundCtx (Runtime.ParkedLane.attach hU idStep)
    monadLift (parkedLaneSet unboundAttachRef
      (some (parkedLaneIOErrorKindOf rU, parkedLaneIOErrorNamesAttach rU)))
    monadLift (parkedLaneStage "PK2" "unbound-attach-refused")
    let hForged ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let forgedCtx : Task.Ctx := { unboundCtx with executorToken := some (Sched.Executor.ownerToken e) }
    let rForged ← parkedLaneRunInCtx forgedCtx (Runtime.ParkedLane.attach hForged idStep)
    monadLift (parkedLaneSet forgedAttachRef
      (some (parkedLaneIOErrorKindOf rForged, parkedLaneIOErrorNamesAttach rForged)))
    let hF ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let foreignCtx : Task.Ctx := { ownerCtx with executorToken := some (Sched.Executor.ownerToken e2) }
    let rF ← parkedLaneRunInCtx foreignCtx (Runtime.ParkedLane.attach hF idStep)
    monadLift (parkedLaneSet foreignAttachRef
      (some (parkedLaneIOErrorKindOf rF, parkedLaneIOErrorNamesAttach rF)))
    monadLift (parkedLaneStage "PK2" "foreign-attach-refused")
    let hD ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    monadLift (parkedLaneStage "PK2" "double-home-new")
    let laneDRes ← parkedLaneRunInCtx ownerCtx (Runtime.ParkedLane.attach hD idStep)
    monadLift (parkedLaneStage "PK2" "double-attach-first")
    let laneD ← match laneDRes with
      | .ok l => pure l
      | .error e => throw e
    let rD ← parkedLaneRunInCtx ownerCtx (Runtime.ParkedLane.attach hD idStep)
    monadLift (parkedLaneSet doubleAttachRef
      (some (parkedLaneIOErrorKindOf rD, parkedLaneIOErrorNamesAttach rD)))
    monadLift (parkedLaneStage "PK2" "double-attach-refused")
    monadLift (Runtime.ParkedLane.Home.close hD)
    let _ ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit laneD)
    monadLift (parkedLaneStage "PK2" "double-attach-exit")
    monadLift (parkedLaneStage "PK2" "release-first")
    monadLift (parkedLaneResolve peerGate1)
    let v1 ← Runtime.ParkedLane.Ticket.await t1
    let offer2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 2)
    let t2 ← parkedLaneRequireOffered offer2 "PK2 setup: offer 2"
    monadLift (parkedLaneResolve peerGate2)
    let v2 ← Runtime.ParkedLane.Ticket.await t2
    monadLift (Runtime.ParkedLane.Home.close h)
    let laneExit ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let pcClose ← parkedLaneCapture (LeanIn.Net.Tcp.PinnedClient.close pc)
    let closeKind := parkedLaneNetOutcomeKind pcClose
    monadLift (parkedLaneResolve peerCloseGate)
    monadLift (parkedLaneStage "PK2" "pinned-attach")
    let hP ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let offCell ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let awaitOff : Task.Async Unit := ⟨fun k ctx => do
      match ← Task.Join.value? offCell with
      | some () => do
          let _ ← IO.Promise.resolve (.ok () : Except IO.Error Unit) pinnedAtAwait
          k () ctx
      | none =>
          Task.Join.onReady offCell ctx (fun () ctx' => k () ctx')
          let _ ← IO.Promise.resolve (.ok () : Except IO.Error Unit) pinnedAtAwait
          pure ()⟩
    let stepP : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => do
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        let out := a * 10 + 1
        monadLift (show IO Unit from pinnedStepLog.atomically do
          set ((← get) ++ [(a, out, tid)]))
        if a == 1 then
          let _ ← Task.EAsync.ofAsync awaitOff
          let resumeTid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
          monadLift (parkedLaneSet pinnedResumeRef (some resumeTid))
          return Runtime.ParkedLane.Step.continue out
        else
          return Runtime.ParkedLane.Step.exit out 77
    let pinnedBody : Runtime.PinnedConn →
        Runtime.Pinned (Except IO.Error (Runtime.ParkedLane.Lane Nat)) :=
      fun _ => do
        let laneP ← Runtime.Pinned.attachLane hP stepP
        pure (.ok laneP)
    let pRes ← parkedLaneCapture (Runtime.connectPinned e addr 10000 pinnedBody)
    let (pinnedAttachKind, pinnedLane?) :=
      match pRes with
      | .error cf => (s!"connectFailure:{parkedLaneConnectFailureText cf}", none)
      | .ok (.done laneP) => ("ok", some laneP)
      | .ok (.lost err) => (s!"lost:{parkedLaneIOErrorKind err}", none)
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks peer2Accepted
    monadLift (parkedLaneResolve peer2Gate)
    let _ ← Runtime.Leaf.awaitPromiseE ownerHooks peer2Done
    let resolver : Task.EAsync IO.Error Unit := do
      let _ ← Task.EAsync.ofAsync (parkedLaneAwaitGateLocal pinnedResolveGo)
      let push ← Task.EAsync.ofAsync Task.Async.push
      monadLift (Task.Join.resolveFirst offCell push ())
    let (pinnedTicket1, pinnedTicket2, pinnedExit) ← match pinnedLane? with
      | some laneP =>
          let _ ← monadLift (parkedLaneStartOn e 1 resolver)
          let offerP1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer hP 1)
          let tP1 ← parkedLaneRequireOffered offerP1 "PK2 setup: pinned offer 1"
          let _ ← Runtime.Leaf.awaitPromiseE ownerHooks pinnedAtAwait
          monadLift (parkedLaneResolve pinnedResolveGo)
          let ticketP1 ← Runtime.ParkedLane.Ticket.await tP1
          let offerP2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer hP 2)
          let tP2 ← parkedLaneRequireOffered offerP2 "PK2 setup: pinned offer 2"
          let ticketP2 ← Runtime.ParkedLane.Ticket.await tP2
          let exP ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit laneP)
          pure (ticketP1, ticketP2, parkedLaneExitText exP)
      | none => pure (0, 0, "-")
    let logs : List ParkedLanePk2Step ← monadLift (parkedLaneGet stepLog)
    let stepInputs := logs.map (fun o => o.cmd)
    let stepValues := logs.map (fun o => o.value)
    let stepTids := logs.map (fun o => o.tid)
    let stepKinds := logs.map (fun o => o.kind)
    let stepTexts := logs.map (fun o => o.text)
    let read1 := logs.find? (fun o => o.cmd == 1)
    let read2 := logs.find? (fun o => o.cmd == 2)
    let step1Tid := read1.map (fun o => o.tid) |>.getD 0
    let step2Tid := read2.map (fun o => o.tid) |>.getD 0
    let step1Kind := read1.map (fun o => o.kind) |>.getD "-"
    let step2Kind := read2.map (fun o => o.kind) |>.getD "-"
    let step1Len := read1.map (fun o => o.value) |>.getD 0
    let step2Len := read2.map (fun o => o.value) |>.getD 0
    let step1Text := read1.map (fun o => o.text) |>.getD "-"
    let step2Text := read2.map (fun o => o.text) |>.getD "-"
    let ticketMatch := v1 == step1Len && v2 == step2Len
    let allStepTidsOwner := stepTids.all (fun t => t == ownerTid)
    let stepCountersNow : Nat × Nat ← monadLift (parkedLaneGet stepCounters)
    let maxConcurrentSteps := stepCountersNow.2
    let secondEntry ← monadLift (parkedLaneGet secondReadRef)
    let (secondKind, secondDetail, secondTid) :=
      match secondEntry with
      | some x => x
      | none => ("-", "-", 0)
    let fwEntry ← monadLift (parkedLaneGet foreignWorkerRef)
    let (fwKind, fwDetail, fwTid) := match fwEntry with | some x => x | none => ("-", "-", 0)
    let feEntry ← monadLift (parkedLaneGet foreignExecRef)
    let (feKind, feDetail, feTid) := match feEntry with | some x => x | none => ("-", "-", 0)
    let unboundEntry ← monadLift (parkedLaneGet unboundAttachRef)
    let (unboundKind, unboundNames) := match unboundEntry with | some x => x | none => ("-", false)
    let forgedEntry ← monadLift (parkedLaneGet forgedAttachRef)
    let (forgedKind, forgedNames) := match forgedEntry with | some x => x | none => ("-", false)
    let foreignEntry ← monadLift (parkedLaneGet foreignAttachRef)
    let (foreignKind, foreignNames) := match foreignEntry with | some x => x | none => ("-", false)
    let doubleEntry ← monadLift (parkedLaneGet doubleAttachRef)
    let (doubleKind, doubleNames) := match doubleEntry with | some x => x | none => ("-", false)
    let pinnedLogs : List (Nat × Nat × Nat) ← monadLift (parkedLaneGet pinnedStepLog)
    let pinnedInputs := pinnedLogs.map (fun r => r.1)
    let pinnedValues := pinnedLogs.map (fun r => r.2.1)
    let pinnedTids := pinnedLogs.map (fun r => r.2.2)
    let pinnedResume ← monadLift (parkedLaneGet pinnedResumeRef)
    let pinnedResumeTid := pinnedResume.getD 0
    let worker1CarrierTid ← monadLift (show IO Nat from do
      let cs : List LeanIn.Sched.CarrierCounters := (← e.metrics).getD []
      return ((cs[1]?.map (fun (c : LeanIn.Sched.CarrierCounters) => c.tid)).getD 0).toNat)
    let foreignExecCarrierTid ← monadLift (show IO Nat from do
      let cs : List LeanIn.Sched.CarrierCounters := (← e2.metrics).getD []
      return ((cs[0]?.map (fun (c : LeanIn.Sched.CarrierCounters) => c.tid)).getD 0).toNat)
    let read1Payload := parkedLaneField (String.fromUTF8! payload1)
    let read2Payload := parkedLaneField (String.fromUTF8! payload2)
    let read1Match := step1Kind == "data" && step1Text == read1Payload &&
      step1Len == payload1.size && step1Tid == ownerTid
    let read2Match := step2Kind == "data" && step2Text == read2Payload &&
      step2Len == payload2.size && step2Tid == ownerTid
    let secondBusy := secondKind == "busy"
    let ownerRefusalText := LeanIn.Net.Tcp.PinnedClient.pinnedClientOwnerRefusalMessage "PinnedClient.recv?"
    let fwOwnerRefusal := fwKind == "io" && fwDetail == ownerRefusalText
    let feOwnerRefusal := feKind == "io" && feDetail == ownerRefusalText
    let lineText :=
      s!"record:parkedlane|case=PK2|capacity=2|ownerTid={ownerTid}" ++
      s!"|worker1CarrierTid={worker1CarrierTid}|foreignExecCarrierTid={foreignExecCarrierTid}" ++
      s!"|stepCount={logs.length}|maxConcurrentSteps={maxConcurrentSteps}" ++
      s!"|stepInputs={parkedLaneNatList stepInputs}|stepValues={parkedLaneNatList stepValues}" ++
      s!"|stepKinds={String.intercalate "," stepKinds}" ++
      s!"|stepTids={parkedLaneNatList stepTids}|allStepTidsOwner={parkedLaneBoolText allStepTidsOwner}" ++
      s!"|stepTexts={String.intercalate "," stepTexts}" ++
      s!"|ticket1={v1}|ticket2={v2}|ticketsMatch={parkedLaneBoolText ticketMatch}" ++
      s!"|read1Kind={step1Kind}|read1Len={step1Len}|read1Tid={step1Tid}" ++
      s!"|read1Text={step1Text}|read1Match={parkedLaneBoolText read1Match}" ++
      s!"|read2Kind={step2Kind}|read2Len={step2Len}|read2Tid={step2Tid}" ++
      s!"|read2Text={step2Text}|read2Match={parkedLaneBoolText read2Match}" ++
      s!"|secondReadKind={secondKind}|secondReadDetail={secondDetail}|secondReadTid={secondTid}" ++
      s!"|secondReadIsBusy={parkedLaneBoolText secondBusy}" ++
      s!"|secondReadOwnerTid={parkedLaneBoolText (secondTid == ownerTid)}" ++
      s!"|foreignWorkerKind={fwKind}|foreignWorkerDetail={fwDetail}|foreignWorkerTid={fwTid}" ++
      s!"|foreignWorkerOwnerRefusal={parkedLaneBoolText fwOwnerRefusal}" ++
      s!"|foreignWorkerCarrierMatch={parkedLaneBoolText (fwTid == worker1CarrierTid)}" ++
      s!"|foreignExecKind={feKind}|foreignExecDetail={feDetail}|foreignExecTid={feTid}" ++
      s!"|foreignExecOwnerRefusal={parkedLaneBoolText feOwnerRefusal}" ++
      s!"|foreignExecCarrierMatch={parkedLaneBoolText (feTid == foreignExecCarrierTid)}" ++
      s!"|unboundAttachKind={unboundKind}|unboundAttachNamesAttach={parkedLaneBoolText unboundNames}" ++
      s!"|forgedAttachKind={forgedKind}|forgedAttachNamesAttach={parkedLaneBoolText forgedNames}" ++
      s!"|foreignAttachKind={foreignKind}|foreignAttachNamesAttach={parkedLaneBoolText foreignNames}" ++
      s!"|doubleAttachKind={doubleKind}|doubleAttachNamesAttach={parkedLaneBoolText doubleNames}" ++
      s!"|pinnedAttachLane={pinnedAttachKind}|pinnedStepInputs={parkedLaneNatList pinnedInputs}" ++
      s!"|pinnedStepValues={parkedLaneNatList pinnedValues}" ++
      s!"|pinnedStepTids={parkedLaneNatList pinnedTids}" ++
      s!"|pinnedResumeTid={pinnedResumeTid}|pinnedTicket1={pinnedTicket1}" ++
      s!"|pinnedTicket2={pinnedTicket2}|pinnedAttachExit={pinnedExit}|closeKind={closeKind}" ++
      s!"|exit={parkedLaneExitText laneExit}"
    monadLift (show IO Unit from line.set lineText)
    monadLift (parkedLaneStage "PK2" "record")
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    parkedLaneResolve pinnedResolveGo
    parkedLaneResolve pinnedAtAwait
  catch _ => pure ()
  try
    carriers1.stop
    carriers1.join
    carriers2.stop
    carriers2.join
    match outcome with
    | .ok () => let _ ← IO.wait peerTask
    | .error _ => pure ()
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"parkedlane|case=PK2|setupError=carrier join: {parkedLaneField je}"
      return 2
  | none, .ok () =>
      IO.println (← line.get)
      return 0
  | none, .error err =>
      IO.println s!"parkedlane|case=PK2|setupError={parkedLaneField err}"
      return 2

private def parkedLanePK4 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let hooks ← Runtime.Hooks.new
  let line ← IO.mkRef ""
  let stepLog ← Std.Mutex.new ([] : List (Nat × Nat))
  let stepEntered ← parkedLaneNewGate
  let stepRelease ← parkedLaneNewGate
  let program : Task.EAsync IO.Error Unit := do
    monadLift (parkedLaneStage "PK4" "start")
    let ownerTid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => do
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        monadLift (parkedLaneAppendPair stepLog (a, tid))
        if a == 1 then
          monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) stepEntered : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks stepRelease
          throw (IO.Error.userError "pk4-step-failure")
        else
          return Runtime.ParkedLane.Step.continue a
    monadLift (parkedLaneStage "PK4" "attach")
    let lane ← Runtime.ParkedLane.attach h step
    monadLift (parkedLaneStage "PK4" "offer")
    let offer1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 1)
    let t1 ← parkedLaneRequireOffered offer1 "PK4 setup: offer 1"
    let _ ← Runtime.Leaf.awaitPromiseE hooks stepEntered
    monadLift (parkedLaneStage "PK4" "step-entered")
    let r2 ← monadLift (Runtime.ParkedLane.Home.tryOffer h 2)
    let t2 ← parkedLaneRequireOffered r2 "PK4 setup: offer 2"
    let r3 ← monadLift (Runtime.ParkedLane.Home.tryOffer h 3)
    let t3 ← parkedLaneRequireOffered r3 "PK4 setup: offer 3"
    monadLift (parkedLaneStage "PK4" "release")
    monadLift (parkedLaneResolve stepRelease)
    monadLift (parkedLaneStage "PK4" "await")
    let t1a ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t1)
    let t1b ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t1)
    let t2a ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t2)
    let t2b ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t2)
    let t3a ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t3)
    let t3b ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t3)
    let ex1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let ex2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let postOffer ← monadLift (Runtime.ParkedLane.Home.tryOffer h 4)
    let logs : List (Nat × Nat) ← monadLift (parkedLaneGet stepLog)
    let stepInputs := logs.map (fun r => r.1)
    let stepTids := logs.map (fun r => r.2)
    let t1aText := parkedLaneTicketText t1a
    let t1bText := parkedLaneTicketText t1b
    let t2aText := parkedLaneTicketText t2a
    let t2bText := parkedLaneTicketText t2b
    let t3aText := parkedLaneTicketText t3a
    let t3bText := parkedLaneTicketText t3b
    let ex1Text := parkedLaneExitText ex1
    let ex2Text := parkedLaneExitText ex2
    let lineText :=
      s!"record:parkedlane|case=PK4|capacity=2|ownerTid={ownerTid}" ++
      s!"|stepCount={logs.length}|stepInputs={parkedLaneNatList stepInputs}" ++
      s!"|stepTids={parkedLaneNatList stepTids}" ++
      s!"|ticket1={t1aText}|ticket1Kind={parkedLaneTicketKind t1a}" ++
      s!"|ticket1Again={t1bText}|ticket1Same={parkedLaneBoolText (t1aText == t1bText)}" ++
      s!"|ticket2={t2aText}|ticket2Kind={parkedLaneTicketKind t2a}" ++
      s!"|ticket2Again={t2bText}|ticket2Same={parkedLaneBoolText (t2aText == t2bText)}" ++
      s!"|ticket3={t3aText}|ticket3Kind={parkedLaneTicketKind t3a}" ++
      s!"|ticket3Again={t3bText}|ticket3Same={parkedLaneBoolText (t3aText == t3bText)}" ++
      s!"|postFailureOffer={parkedLaneOfferKind postOffer}" ++
      s!"|exit={ex1Text}|exitAgain={ex2Text}" ++
      s!"|exitSame={parkedLaneBoolText (ex1Text == ex2Text)}"
    monadLift (show IO Unit from line.set lineText)
    monadLift (parkedLaneStage "PK4" "record")
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"parkedlane|case=PK4|setupError=carrier join: {parkedLaneField je}"
      return 2
  | none, .ok () =>
      IO.println (← line.get)
      return 0
  | none, .error err =>
      IO.println s!"parkedlane|case=PK4|setupError={parkedLaneField err}"
      return 2

/-! ## Cancellation-handler scoped VM observations (CH2)

Each phase runs one `Runtime.VM` machine through `VM.runAsyncScoped scope (VM.requestScope machine)` on a
fresh carrier loop, cancels it from outside with the public `Scope.cancelNow` from a dedicated thread, probes
the request outcome synchronously at cancellation, supplies the natural release twice, and repeats the
cancellation and `Scope.exit`. Only public operations are used; every observation is one
`record:cancelhandler|case=CH2|...` line and the shell fixture owns the assertions. -/

private def chField (s : String) : String :=
  (s.replace "|" "/").replace "\n" " "

private def chBool (b : Bool) : String := if b then "yes" else "no"

private def ch2ErrText (e : IO.Error) : String :=
  match e with
  | .userError m => s!"userError:{m}"
  | _ => chField (toString e)

private def ch2OutcomeKind (o : Option (Runtime.Outcome Unit)) : String :=
  match o with
  | none => "pending"
  | some (.ok _) => "ok"
  | some (.error _) => "error"
  | some (.aborted _) => "aborted"

private def ch2OutcomeText (o : Option (Runtime.Outcome Unit)) : String :=
  match o with
  | none => "pending"
  | some (.ok _) => "ok"
  | some (.error e) => s!"error:{ch2ErrText e}"
  | some (.aborted r) => s!"aborted:{ch2ErrText r}"

private def ch2OutcomeReason (o : Option (Runtime.Outcome Unit)) : String :=
  match o with
  | none => "-"
  | some (.ok _) => "-"
  | some (.error e) => ch2ErrText e
  | some (.aborted r) => ch2ErrText r

/-- A never-firing fake clock for the timer phases: `scheduleCancel` records a pending timer and returns a
retirement action that removes that exact entry and runs the clock's token-selected continuation. -/
private structure Ch2FakeClockState where
  nextId : Nat := 0
  timers : List (Nat × LeanIn.Task.Cancel × IO Unit × IO Unit) := []
  fires : Nat := 0
  retires : Nat := 0

private structure Ch2FakeClock where
  state : Std.Mutex Ch2FakeClockState

private def Ch2FakeClock.new : IO Ch2FakeClock :=
  return { state := ← Std.Mutex.new {} }

private def Ch2FakeClock.pending (c : Ch2FakeClock) : IO Nat :=
  c.state.atomically do return (← get).timers.length

private def Ch2FakeClock.fires (c : Ch2FakeClock) : IO Nat :=
  c.state.atomically do return (← get).fires

private def Ch2FakeClock.retires (c : Ch2FakeClock) : IO Nat :=
  c.state.atomically do return (← get).retires

private def Ch2FakeClock.fireAll (c : Ch2FakeClock) : IO Nat := do
  let ts ← c.state.atomically do
    let s ← get
    set { s with timers := [] }
    pure s.timers
  let mut fired := 0
  for (_, cancel, fire, onCancel) in ts do
    if ← LeanIn.Task.Cancel.isSet cancel then
      onCancel
    else
      fired := fired + 1
      c.state.atomically do modify (fun s => { s with fires := s.fires + 1 })
      fire
  return fired

private def Ch2FakeClock.clock (c : Ch2FakeClock) : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => Runtime.Time.never
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ cancel fire onCancel => do
      let id ← c.state.atomically do
        let s ← get
        let id := s.nextId
        set { s with nextId := id + 1, timers := s.timers ++ [(id, cancel, fire, onCancel)] }
        pure id
      let retire : IO Unit := do
        let taken ← c.state.atomically do
          let s ← get
          let hit := s.timers.filter (fun t => t.1 == id)
          let rest := s.timers.filter (fun t => t.1 != id)
          set { s with timers := rest, retires := s.retires + (if hit.isEmpty then 0 else 1) }
          pure hit
        for (_, cancel, fire, onCancel) in taken do
          if ← LeanIn.Task.Cancel.isSet cancel then onCancel else fire
      return retire
  , swept := false }

private structure Ch2Refs where
  stage : Std.Mutex Bool
  postSteps : Std.Mutex Nat
  leafWithdraws : Std.Mutex Nat
  leafCallback : Std.Mutex (Option (Unit → IO Unit))

private def Ch2Refs.new : IO Ch2Refs := do
  return { stage := ← Std.Mutex.new false,
           postSteps := ← Std.Mutex.new (0 : Nat),
           leafWithdraws := ← Std.Mutex.new (0 : Nat),
           leafCallback := ← Std.Mutex.new (none : Option (Unit → IO Unit)) }

private def Ch2Refs.step {α : Type} (refs : Ch2Refs) (effect : Runtime.VM α) : Runtime.VM Unit := do
  monadLift (show IO Unit from refs.stage.atomically do set true)
  let _ ← effect
  monadLift (show IO Unit from refs.postSteps.atomically do modify (· + 1))

private structure Ch2Setup where
  machine : Runtime.VM Unit
  cleanup : IO Bool
  release : LeanIn.Task.EAsync IO.Error String
  pendingTimers : IO Nat
  timerFires : IO Nat
  timerRetires : IO Nat
  leafWithdraw : Bool

private def ch2AdoptCleanup (lp : Runtime.Io.CarrierLoop) :
    LeanIn.Task.EAsync IO.Error Runtime.Conn := do
  let (left, right) ← monadLift (LeanIn.Net.Pipe.pair : IO (LeanIn.Net.Pipe.End × LeanIn.Net.Pipe.End))
  let conn ← LeanIn.Net.Pipe.End.adopt left lp
  monadLift (LeanIn.Net.Pipe.End.dispose right : IO Unit)
  pure conn

private def ch2AdoptPair (lp : Runtime.Io.CarrierLoop) :
    LeanIn.Task.EAsync IO.Error (Runtime.Conn × Runtime.Conn) := do
  let (left, right) ← monadLift (LeanIn.Net.Pipe.pair : IO (LeanIn.Net.Pipe.End × LeanIn.Net.Pipe.End))
  let a ← LeanIn.Net.Pipe.End.adopt left lp
  let b ← LeanIn.Net.Pipe.End.adopt right lp
  pure (a, b)

private def ch2RunPhase (lp : Runtime.Io.CarrierLoop) (e : Runtime.Executor 256)
    (form variant : String)
    (make : Runtime.Io.CarrierLoop → Ch2Refs → LeanIn.Task.EAsync IO.Error Ch2Setup) : IO String := do
  let refs ← Ch2Refs.new
  let setupRes ← Runtime.runOn lp e (make lp refs)
  let setup ← match setupRes with
    | .ok s => pure s
    | .error err => throw (IO.userError s!"CH2 {form}: setup failed: {toString err}")
  let scope ← Runtime.Scope.new
  let exitCount ← Std.Mutex.new (0 : Nat)
  let closeOk ← Std.Mutex.new false
  Runtime.Scope.onExit scope (do
    exitCount.atomically do modify (· + 1)
    let ok ← setup.cleanup
    closeOk.atomically do set ok)
  let outcomeRef ← Std.Mutex.new (none : Option (Runtime.Outcome Unit))
  let resolutions ← Std.Mutex.new (0 : Nat)
  let stageRef ← Std.Mutex.new false
  let outcomeAtStageRef ← Std.Mutex.new "pending"
  let pendingBeforeRef ← Std.Mutex.new (0 : Nat)
  let pendingAfterRef ← Std.Mutex.new (0 : Nat)
  let outcomeBeforeRef ← Std.Mutex.new (none : Option (Runtime.Outcome Unit))
  let outcomeAfterRef ← Std.Mutex.new (none : Option (Runtime.Outcome Unit))
  let resAtCancelRef ← Std.Mutex.new (0 : Nat)
  let resAfterRef ← Std.Mutex.new (0 : Nat)
  let postStepsRef ← Std.Mutex.new (0 : Nat)
  let exitBeforeRef ← Std.Mutex.new (0 : Nat)
  let exitAfterRef ← Std.Mutex.new (0 : Nat)
  let lateTextRef ← Std.Mutex.new "-"
  let lateFiresRef ← Std.Mutex.new (0 : Nat)
  let timerRetiresRef ← Std.Mutex.new (0 : Nat)
  let leafWithdrawsRef ← Std.Mutex.new (0 : Nat)
  let go ← CsEvent.new
  let cancelDone ← CsEvent.new
  let cancelErr ← Std.Mutex.new (none : Option String)
  let cancelTask ← IO.asTask (do
    CsEvent.wait go
    try
      Runtime.Scope.cancelNow scope
    catch e =>
      cancelErr.atomically do set (some (toString e))
    CsEvent.signal cancelDone) _root_.Task.Priority.dedicated
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let launch : LeanIn.Task.EAsync IO.Error Unit := ⟨fun k ctx => do
        Runtime.VM.runAsyncScoped scope (Runtime.VM.requestScope setup.machine)
          (fun o => do
            resolutions.atomically do modify (· + 1)
            outcomeRef.atomically do set (some o))
        k (.ok ()) ctx⟩
    let _ ← launch
    let stage ← monadLift (show IO Bool from refs.stage.atomically do get)
    monadLift (show IO Unit from stageRef.atomically do set stage)
    let outcomeAtStage ← monadLift (show IO (Option (Runtime.Outcome Unit)) from outcomeRef.atomically do get)
    monadLift (show IO Unit from outcomeAtStageRef.atomically do set (ch2OutcomeKind outcomeAtStage))
    let pendingBefore ← monadLift setup.pendingTimers
    monadLift (show IO Unit from pendingBeforeRef.atomically do set pendingBefore)
    monadLift (show IO Unit from CsEvent.signal go)
    monadLift (show IO Unit from CsEvent.wait cancelDone)
    let _ ← monadLift (show IO (Except IO.Error Unit) from IO.wait cancelTask)
    match ← monadLift (show IO (Option String) from cancelErr.atomically do get) with
    | some msg => monadLift (throw (IO.userError s!"CH2 {form}: cancel failed: {msg}") : IO Unit)
    | none => pure ()
    let outcomeBefore ← monadLift (show IO (Option (Runtime.Outcome Unit)) from outcomeRef.atomically do get)
    monadLift (show IO Unit from outcomeBeforeRef.atomically do set outcomeBefore)
    let resBefore ← monadLift (show IO Nat from resolutions.atomically do get)
    monadLift (show IO Unit from resAtCancelRef.atomically do set resBefore)
    let pendingAfter ← monadLift setup.pendingTimers
    monadLift (show IO Unit from pendingAfterRef.atomically do set pendingAfter)
    monadLift (Runtime.Scope.cancelNow scope : IO Unit)
    let late1 ← setup.release
    let _ ← setup.release
    monadLift (show IO Unit from lateTextRef.atomically do set late1)
    let lateFires ← monadLift setup.timerFires
    monadLift (show IO Unit from lateFiresRef.atomically do set lateFires)
    let timerRetires ← monadLift setup.timerRetires
    monadLift (show IO Unit from timerRetiresRef.atomically do set timerRetires)
    let outcomeAfter ← monadLift (show IO (Option (Runtime.Outcome Unit)) from outcomeRef.atomically do get)
    monadLift (show IO Unit from outcomeAfterRef.atomically do set outcomeAfter)
    let resAfter ← monadLift (show IO Nat from resolutions.atomically do get)
    monadLift (show IO Unit from resAfterRef.atomically do set resAfter)
    let postSteps ← monadLift (show IO Nat from refs.postSteps.atomically do get)
    monadLift (show IO Unit from postStepsRef.atomically do set postSteps)
    let leafWithdraws ← monadLift (show IO Nat from refs.leafWithdraws.atomically do get)
    monadLift (show IO Unit from leafWithdrawsRef.atomically do set leafWithdraws)
    let exits ← monadLift (show IO Nat from exitCount.atomically do get)
    monadLift (show IO Unit from exitBeforeRef.atomically do set exits)
    monadLift (Runtime.Scope.exit scope : IO Unit)
    let exitsAfter ← monadLift (show IO Nat from exitCount.atomically do get)
    monadLift (show IO Unit from exitAfterRef.atomically do set exitsAfter)
    pure ()
  let outcome ← Runtime.runOn lp e program
  let _ ← match outcome with
    | .error err => throw (IO.userError s!"CH2 {form}: phase failed: {toString err}")
    | .ok () => pure ()
  let stage ← stageRef.atomically do get
  let outcomeAtStage ← outcomeAtStageRef.atomically do get
  let pendingBefore ← pendingBeforeRef.atomically do get
  let pendingAfter ← pendingAfterRef.atomically do get
  let outcomeBefore ← outcomeBeforeRef.atomically do get
  let outcomeAfter ← outcomeAfterRef.atomically do get
  let resAtCancel ← resAtCancelRef.atomically do get
  let resAfter ← resAfterRef.atomically do get
  let postSteps ← postStepsRef.atomically do get
  let exits ← exitBeforeRef.atomically do get
  let exitsAfter ← exitAfterRef.atomically do get
  let lateText ← lateTextRef.atomically do get
  let lateFires ← lateFiresRef.atomically do get
  let timerRetires ← timerRetiresRef.atomically do get
  let leafWithdraws ← leafWithdrawsRef.atomically do get
  let closed ← closeOk.atomically do get
  let beforeText := ch2OutcomeText outcomeBefore
  let afterText := ch2OutcomeText outcomeAfter
  let lateIgnored := (beforeText == afterText) && resAtCancel == 1 && resAfter == 1 && postSteps == 0
  let variantField := if variant.isEmpty then "" else s!"|variant={variant}"
  let recordLine :=
    s!"record:cancelhandler|case=CH2|form={form}{variantField}" ++
    s!"|stage={chBool stage}|outcomeAtStage={outcomeAtStage}" ++
    s!"|outcomeBefore={ch2OutcomeKind outcomeBefore}|reasonBefore={chField (ch2OutcomeReason outcomeBefore)}" ++
    s!"|settledAtCancel={chBool outcomeBefore.isSome}" ++
    s!"|outcomeAfter={ch2OutcomeKind outcomeAfter}|sameOutcome={chBool (beforeText == afterText)}" ++
    s!"|resolutionsAtCancel={resAtCancel}|resolutionsAfter={resAfter}" ++
    s!"|postSteps={postSteps}" ++
    s!"|exitCount={exits}|exitAfterRepeat={exitsAfter}" ++
    s!"|pendingTimersBefore={pendingBefore}|pendingTimersAfter={pendingAfter}" ++
    s!"|timerRetires={timerRetires}|timerFiresLate={lateFires}|cleanupClose={chBool closed}" ++
    s!"|lateRelease={chField lateText}|lateIgnored={chBool lateIgnored}" ++
    s!"|leafWithdraw={chBool setup.leafWithdraw}|leafWithdrawCount={leafWithdraws}"
  return recordLine

/-- **CH2 observation mode.** One fresh phase per scoped VM parking effect (`recvE`, `recvTimeoutE`, `sendE`,
`sendAllE`, `sleepE`, and `ioLeaf` both with and without a leaf-registered withdrawal). Every record is a
`record:cancelhandler|case=CH2|...` line; the shell fixture owns the assertions. -/
private def cancelHandlerCH2 : IO UInt32 := do
  let payload : ByteArray := ByteArray.mk (Array.replicate (1024 * 1024) (0 : UInt8))
  let chunk : ByteArray := ByteArray.mk (Array.replicate 65536 (0 : UInt8))
  let chunks : Array ByteArray := Array.replicate 16 chunk
  let lateBytes : ByteArray := "late".toUTF8
  let runOne (form variant : String)
      (make : Runtime.Io.CarrierLoop → Ch2Refs → LeanIn.Task.EAsync IO.Error Ch2Setup) : IO Unit := do
    let rec' ← Runtime.withCarrierLoop fun lp => do
      let e ← Sched.Executor.new LeanIn.Task.Item 256 1
      ch2RunPhase lp e form variant make
    IO.println rec'
  runOne "recvE" "" (fun lp refs => do
    let (conn, peer) ← ch2AdoptPair lp
    let cleanupConn ← ch2AdoptCleanup lp
    let machine := Ch2Refs.step refs (Runtime.VM.recv conn)
    let release : LeanIn.Task.EAsync IO.Error String := do
      let r ← try
          let _ ← LeanIn.Runtime.Io.send peer lateBytes
          pure "sent"
        catch e => pure s!"send-error:{ch2ErrText e}"
      pure r
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release, pendingTimers := pure (0 : Nat),
           timerFires := pure (0 : Nat), timerRetires := pure (0 : Nat),
           leafWithdraw := false })
  runOne "recvTimeoutE" "" (fun lp refs => do
    let (conn, peer) ← ch2AdoptPair lp
    let cleanupConn ← ch2AdoptCleanup lp
    let clockState ← monadLift (Ch2FakeClock.new : IO Ch2FakeClock)
    let clock := Ch2FakeClock.clock clockState
    let effect : Runtime.VM Unit := do
      let _ ← Runtime.VM.recvTimeout conn clock (Std.Time.Millisecond.Offset.ofNat 60000)
      pure ()
    let machine := Ch2Refs.step refs effect
    let release : LeanIn.Task.EAsync IO.Error String := do
      let fired ← monadLift (Ch2FakeClock.fireAll clockState : IO Nat)
      let r ← try
          let _ ← LeanIn.Runtime.Io.send peer lateBytes
          pure "sent"
        catch e => pure s!"send-error:{ch2ErrText e}"
      pure s!"clockFires={fired},peer={r}"
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release,
           pendingTimers := (Ch2FakeClock.pending clockState : IO Nat),
           timerFires := (Ch2FakeClock.fires clockState : IO Nat),
           timerRetires := (Ch2FakeClock.retires clockState : IO Nat),
           leafWithdraw := false })
  runOne "sendE" "" (fun lp refs => do
    let (conn, peer) ← ch2AdoptPair lp
    let cleanupConn ← ch2AdoptCleanup lp
    let machine := Ch2Refs.step refs (Runtime.VM.send conn payload)
    let release : LeanIn.Task.EAsync IO.Error String := do
      let drained ← try
          let d ← LeanIn.Runtime.Io.recv peer 65536
          pure (match d with
            | some bs => s!"read={bs.size}"
            | none => "read=eof")
        catch e => pure s!"read-error:{ch2ErrText e}"
      let closed ← monadLift (LeanIn.Runtime.Io.closeRaw conn : IO Bool)
      let after ← try
          let d ← LeanIn.Runtime.Io.recv peer 65536
          pure (match d with
            | some bs => s!"read={bs.size}"
            | none => "read=eof")
        catch e => pure s!"read-error:{ch2ErrText e}"
      pure s!"{drained};close={chBool closed};{after}"
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release, pendingTimers := pure (0 : Nat),
           timerFires := pure (0 : Nat), timerRetires := pure (0 : Nat),
           leafWithdraw := false })
  runOne "sendAllE" "" (fun lp refs => do
    let (conn, peer) ← ch2AdoptPair lp
    let cleanupConn ← ch2AdoptCleanup lp
    let machine := Ch2Refs.step refs (Runtime.VM.sendAll conn chunks)
    let release : LeanIn.Task.EAsync IO.Error String := do
      let drained ← try
          let d ← LeanIn.Runtime.Io.recv peer 65536
          pure (match d with
            | some bs => s!"read={bs.size}"
            | none => "read=eof")
        catch e => pure s!"read-error:{ch2ErrText e}"
      let closed ← monadLift (LeanIn.Runtime.Io.closeRaw conn : IO Bool)
      let after ← try
          let d ← LeanIn.Runtime.Io.recv peer 65536
          pure (match d with
            | some bs => s!"read={bs.size}"
            | none => "read=eof")
        catch e => pure s!"read-error:{ch2ErrText e}"
      pure s!"{drained};close={chBool closed};{after}"
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release, pendingTimers := pure (0 : Nat),
           timerFires := pure (0 : Nat), timerRetires := pure (0 : Nat),
           leafWithdraw := false })
  runOne "sleepE" "" (fun lp refs => do
    let cleanupConn ← ch2AdoptCleanup lp
    let clockState ← monadLift (Ch2FakeClock.new : IO Ch2FakeClock)
    let clock := Ch2FakeClock.clock clockState
    let machine := Ch2Refs.step refs
      (Runtime.VM.sleep clock (Std.Time.Millisecond.Offset.ofNat 60000))
    let release : LeanIn.Task.EAsync IO.Error String := do
      let fired ← monadLift (Ch2FakeClock.fireAll clockState : IO Nat)
      pure s!"clockFires={fired}"
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release,
           pendingTimers := (Ch2FakeClock.pending clockState : IO Nat),
           timerFires := (Ch2FakeClock.fires clockState : IO Nat),
           timerRetires := (Ch2FakeClock.retires clockState : IO Nat),
           leafWithdraw := false })
  runOne "ioLeaf" "no-withdraw" (fun lp refs => do
    let cleanupConn ← ch2AdoptCleanup lp
    let effect : Runtime.VM Unit := Runtime.VM.ioE fun kok _kerr => do
      refs.leafCallback.atomically do set (some (fun (_ : Unit) => kok ()))
    let machine := Ch2Refs.step refs effect
    let release : LeanIn.Task.EAsync IO.Error String := ⟨fun k ctx => do
      match ← refs.leafCallback.atomically do get with
      | some cb => cb ()
      | none => pure ()
      k (.ok "callback") ctx⟩
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release, pendingTimers := pure (0 : Nat),
           timerFires := pure (0 : Nat), timerRetires := pure (0 : Nat),
           leafWithdraw := false })
  runOne "ioLeaf" "with-withdraw" (fun lp refs => do
    let cleanupConn ← ch2AdoptCleanup lp
    let effect : Runtime.VM Unit := .ioLeaf fun scope kok _kerr _kab => do
      match scope with
      | some s =>
          let _ ← Runtime.Scope.addWait s (do
            refs.leafWithdraws.atomically do modify (· + 1))
          pure ()
      | none => pure ()
      refs.leafCallback.atomically do set (some (fun (_ : Unit) => kok ()))
    let machine := Ch2Refs.step refs effect
    let release : LeanIn.Task.EAsync IO.Error String := ⟨fun k ctx => do
      match ← refs.leafCallback.atomically do get with
      | some cb => cb ()
      | none => pure ()
      k (.ok "callback") ctx⟩
    pure { machine := machine,
           cleanup := (LeanIn.Runtime.Io.closeRaw cleanupConn : IO Bool),
           release := release, pendingTimers := pure (0 : Nat),
           timerFires := pure (0 : Nat), timerRetires := pure (0 : Nat),
           leafWithdraw := true })
  return 0

/-! ## Cancellation-handler ordering, cleanup and ParkedLane composition (CH3)

Phase (a) mirrors delivery-before-retirement on a scoped VM read: completion delivered before cancellation in
one run, cancellation before late completion in the other. Phase (b) withdraws a raw timed read first and
supplies late peer bytes and a clock advance. Phase (c) probes a gated counted cleanup on a cancelled task
before and after release, for `Async.finally` and for `Task.onCancel` including cleanup-failure separation.
Phase (d) composes `ParkedLane.Home.cancel` with a gated in-flight step cleanup on a one-carrier metered
executor. Every observation is a `record:cancelhandler|case=CH3|...` line. -/

private def ch3OutcomeKind {α : Type} : Option (Runtime.Outcome α) → String
  | none => "pending"
  | some (.ok _) => "ok"
  | some (.error _) => "error"
  | some (.aborted _) => "aborted"

private def ch3OutcomeBytes : Option (Runtime.Outcome (Option ByteArray)) → Nat
  | some (.ok (some bs)) => bs.size
  | _ => 0

private def ch3ExceptKind {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error (.userError _) => "userError"
  | .error _ => "otherError"

private def ch3ExceptText {α : Type} : Except IO.Error α → String
  | .ok _ => "-"
  | .error (.userError m) => s!"userError:{m}"
  | .error _ => "-"

private def ch3PhaseA (completionFirst : Bool) : IO String := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let scope ← Runtime.Scope.new
  let exitCount ← Std.Mutex.new (0 : Nat)
  Runtime.Scope.onExit scope (exitCount.atomically do modify (· + 1))
  let outcomeRef ← Std.Mutex.new (none : Option (Runtime.Outcome (Option ByteArray)))
  let resolutions ← Std.Mutex.new (0 : Nat)
  let postSteps ← Std.Mutex.new (0 : Nat)
  let stage ← Std.Mutex.new false
  let stageOkRef ← Std.Mutex.new false
  let atStageRef ← Std.Mutex.new "pending"
  let beforeCancelRef ← Std.Mutex.new (none : Option (Runtime.Outcome (Option ByteArray)))
  let afterCancelRef ← Std.Mutex.new (none : Option (Runtime.Outcome (Option ByteArray)))
  let afterReleaseRef ← Std.Mutex.new (none : Option (Runtime.Outcome (Option ByteArray)))
  let lateTextRef ← Std.Mutex.new "-"
  let exitRef ← Std.Mutex.new (0 : Nat)
  Runtime.withCarrierLoop fun lp => do
    let pairRes ← Runtime.runOn lp e (do
      let (left, right) ← monadLift (LeanIn.Net.Pipe.pair : IO (LeanIn.Net.Pipe.End × LeanIn.Net.Pipe.End))
      let conn ← LeanIn.Net.Pipe.End.adopt left lp
      let peer ← LeanIn.Net.Pipe.End.adopt right lp
      pure (conn, peer) : LeanIn.Task.EAsync IO.Error (Runtime.Conn × Runtime.Conn))
    let (conn, peer) ← match pairRes with
      | .ok p => pure p
      | .error err => throw (IO.userError s!"CH3 phase a: pipe setup failed: {toString err}")
    let machine : Runtime.VM (Option ByteArray) := do
      monadLift (show IO Unit from stage.atomically do set true)
      let d ← Runtime.VM.recv conn
      monadLift (show IO Unit from postSteps.atomically do modify (· + 1))
      pure d
    let program : LeanIn.Task.EAsync IO.Error Unit := do
      let launch : LeanIn.Task.EAsync IO.Error Unit := ⟨fun k ctx => do
          Runtime.VM.runAsyncScoped scope (Runtime.VM.requestScope machine)
            (fun o => do
              resolutions.atomically do modify (· + 1)
              outcomeRef.atomically do set (some o))
          k (.ok ()) ctx⟩
      let _ ← launch
      let st ← monadLift (show IO Bool from stage.atomically do get)
      monadLift (show IO Unit from stageOkRef.atomically do set st)
      let atStage ← monadLift (show IO (Option (Runtime.Outcome (Option ByteArray)))
        from outcomeRef.atomically do get)
      monadLift (show IO Unit from atStageRef.atomically do set (ch3OutcomeKind atStage))
      if completionFirst then
        let sent ← try
            let _ ← LeanIn.Runtime.Io.send peer "data".toUTF8
            pure "sent"
          catch e => pure s!"send-error:{ch2ErrText e}"
        monadLift (show IO Unit from lateTextRef.atomically do set sent)
        let beforeCancel ← monadLift (show IO (Option (Runtime.Outcome (Option ByteArray)))
          from outcomeRef.atomically do get)
        monadLift (show IO Unit from beforeCancelRef.atomically do set beforeCancel)
        monadLift (Runtime.Scope.cancelNow scope : IO Unit)
        let afterCancel ← monadLift (show IO (Option (Runtime.Outcome (Option ByteArray)))
          from outcomeRef.atomically do get)
        monadLift (show IO Unit from afterCancelRef.atomically do set afterCancel)
        let _ ← try
            let _ ← LeanIn.Runtime.Io.send peer "late".toUTF8
            pure ()
          catch _ => pure ()
        let afterRelease ← monadLift (show IO (Option (Runtime.Outcome (Option ByteArray)))
          from outcomeRef.atomically do get)
        monadLift (show IO Unit from afterReleaseRef.atomically do set afterRelease)
      else
        monadLift (Runtime.Scope.cancelNow scope : IO Unit)
        let beforeCancel ← monadLift (show IO (Option (Runtime.Outcome (Option ByteArray)))
          from outcomeRef.atomically do get)
        monadLift (show IO Unit from beforeCancelRef.atomically do set beforeCancel)
        let _ ← try
            let _ ← LeanIn.Runtime.Io.send peer "late".toUTF8
            pure ()
          catch _ => pure ()
        let afterRelease ← monadLift (show IO (Option (Runtime.Outcome (Option ByteArray)))
          from outcomeRef.atomically do get)
        monadLift (show IO Unit from afterReleaseRef.atomically do set afterRelease)
        monadLift (show IO Unit from afterCancelRef.atomically do set afterRelease)
        monadLift (show IO Unit from lateTextRef.atomically do set "late-sent")
      monadLift (Runtime.Scope.cancelNow scope : IO Unit)
      let exits ← monadLift (show IO Nat from exitCount.atomically do get)
      monadLift (show IO Unit from exitRef.atomically do set exits)
      monadLift (Runtime.Scope.exit scope : IO Unit)
      pure ()
    let outcome ← Runtime.runOn lp e program
    let _ ← match outcome with
      | .error err => throw (IO.userError s!"CH3 phase a: phase failed: {toString err}")
      | .ok () => pure ()
  let stageOk ← stageOkRef.atomically do get
  let atStage ← atStageRef.atomically do get
  let beforeCancel ← beforeCancelRef.atomically do get
  let afterCancel ← afterCancelRef.atomically do get
  let afterRelease ← afterReleaseRef.atomically do get
  let lateText ← lateTextRef.atomically do get
  let postStepsV ← postSteps.atomically do get
  let resolutionsV ← resolutions.atomically do get
  let exits ← exitRef.atomically do get
  let beforeKind := ch3OutcomeKind beforeCancel
  let afterCancelKind := ch3OutcomeKind afterCancel
  let afterReleaseKind := ch3OutcomeKind afterRelease
  let bytes := ch3OutcomeBytes afterRelease
  let same := beforeKind == afterCancelKind && beforeKind == afterReleaseKind
  let phase := if completionFirst then "a-completion-first" else "a-cancellation-first"
  let recordLine :=
    s!"record:cancelhandler|case=CH3|phase={phase}|stage={chBool stageOk}" ++
    s!"|outcomeAtStage={atStage}|outcomeBeforeCancel={beforeKind}" ++
    s!"|outcomeAfterCancel={afterCancelKind}|outcomeAfterRelease={afterReleaseKind}" ++
    s!"|sameOutcome={chBool same}|deliveredBytes={bytes}" ++
    s!"|postSteps={postStepsV}|resolutions={resolutionsV}" ++
    s!"|exitCount={exits}|lateRelease={lateText}"
  pure recordLine

private def ch3PhaseB : IO String := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let callbacks ← Std.Mutex.new (0 : Nat)
  let callbackText ← Std.Mutex.new "-"
  let clockState ← Ch2FakeClock.new
  let clock := Ch2FakeClock.clock clockState
  let pendingBeforeRef ← Std.Mutex.new (0 : Nat)
  let pendingAfterRef ← Std.Mutex.new (0 : Nat)
  let retiresRef ← Std.Mutex.new (0 : Nat)
  let lateFiresRef ← Std.Mutex.new (0 : Nat)
  let lateTextRef ← Std.Mutex.new "-"
  Runtime.withCarrierLoop fun lp => do
    let pairRes ← Runtime.runOn lp e (do
      let (left, right) ← monadLift (LeanIn.Net.Pipe.pair : IO (LeanIn.Net.Pipe.End × LeanIn.Net.Pipe.End))
      let conn ← LeanIn.Net.Pipe.End.adopt left lp
      let peer ← LeanIn.Net.Pipe.End.adopt right lp
      pure (conn, peer) : LeanIn.Task.EAsync IO.Error (Runtime.Conn × Runtime.Conn))
    let (conn, peer) ← match pairRes with
      | .ok p => pure p
      | .error err => throw (IO.userError s!"CH3 phase b: pipe setup failed: {toString err}")
    let program : LeanIn.Task.EAsync IO.Error Unit := do
      let withdraw ← monadLift (LeanIn.Runtime.Io.recvTimeoutWithdrawable conn clock.scheduleCancel
        (Std.Time.Millisecond.Offset.ofNat 60000) 64 fun r => do
          callbacks.atomically do modify (· + 1)
          let t := match r with
            | none => "none"
            | some (.ok (some bs)) => s!"bytes:{bs.size}"
            | some (.ok none) => "eof"
            | some (.error e) => s!"error:{ch2ErrText e}"
          callbackText.atomically do set t)
      let pb ← monadLift (Ch2FakeClock.pending clockState : IO Nat)
      monadLift (show IO Unit from pendingBeforeRef.atomically do set pb)
      monadLift (withdraw : IO Unit)
      monadLift (withdraw : IO Unit)
      let pa ← monadLift (Ch2FakeClock.pending clockState : IO Nat)
      monadLift (show IO Unit from pendingAfterRef.atomically do set pa)
      let rf ← monadLift (Ch2FakeClock.retires clockState : IO Nat)
      monadLift (show IO Unit from retiresRef.atomically do set rf)
      let fired ← monadLift (Ch2FakeClock.fireAll clockState : IO Nat)
      monadLift (show IO Unit from lateFiresRef.atomically do set fired)
      let sent ← try
          let _ ← LeanIn.Runtime.Io.send peer "late".toUTF8
          pure "sent"
        catch e => pure s!"send-error:{ch2ErrText e}"
      let _ ← try
          let _ ← LeanIn.Runtime.Io.send peer "late2".toUTF8
          pure ()
        catch _ => pure ()
      monadLift (show IO Unit from lateTextRef.atomically do set sent)
      pure ()
    let outcome ← Runtime.runOn lp e program
    let _ ← match outcome with
      | .error err => throw (IO.userError s!"CH3 phase b: phase failed: {toString err}")
      | .ok () => pure ()
  let pendingBefore ← pendingBeforeRef.atomically do get
  let pendingAfter ← pendingAfterRef.atomically do get
  let retires ← retiresRef.atomically do get
  let lateFires ← lateFiresRef.atomically do get
  let lateCallbacks ← callbacks.atomically do get
  let cbText ← callbackText.atomically do get
  let lateText ← lateTextRef.atomically do get
  let recordLine :=
    s!"record:cancelhandler|case=CH3|phase=b|registered={chBool (pendingBefore == 1)}" ++
    s!"|pendingTimersBefore={pendingBefore}|pendingTimersAfter={pendingAfter}" ++
    s!"|timerRetires={retires}|lateClockFires={lateFires}" ++
    s!"|lateCallbacks={lateCallbacks}|callbackAfterWithdraw={cbText}" ++
    s!"|lateRelease={chField lateText}|withdrawCalls=2"
  pure recordLine

private def ch3PhaseCFinalizer : LeanIn.Task.Async String := do
  let bodyStarted ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupEntered ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupGate ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let probeStarted ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupCount ← monadLift (IO.mkRef (0 : Nat))
  let cancelErr ← monadLift (IO.mkRef (none : Option String))
  let probeOutcome ← monadLift (IO.mkRef (none : Option (Except IO.Error Unit)))
  let cancelDoneCell ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let cancelDoneTok ← monadLift LeanIn.Task.Cancel.new
  let sharedPush ← LeanIn.Task.Async.resumeShared
  let h ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally»
    (do
      cfTaskSignal bodyStarted
      let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
      pure (Except.ok () : Except IO.Error Unit))
    (do
      cfTaskSignal cleanupEntered
      cfTaskWait cleanupGate
      monadLift (cleanupCount.modify (· + 1) : IO Unit)))
  cfTaskWait bodyStarted
  let cancelThread ← monadLift (IO.asTask (do
    try
      LeanIn.Task.Task.cancel h sharedPush
        (Except.error (IO.userError "ch3: c-finalizer cancelled") : Except IO.Error Unit)
    catch e => cancelErr.set (some (toString e))
    let _ ← LeanIn.Task.Join.resolveFirst? cancelDoneCell sharedPush ()
    pure ()) _root_.Task.Priority.dedicated)
  let _ ← LeanIn.Task.Async.await (⟨cancelDoneCell, cancelDoneTok⟩ : LeanIn.Task.Task Unit)
  let _ ← monadLift (IO.wait cancelThread : IO (Except IO.Error Unit))
  match ← monadLift (cancelErr.get : IO (Option String)) with
  | some e => monadLift (throw (IO.userError s!"ch3: c-finalizer cancel thread failed: {e}") : IO Unit)
  | none => pure ()
  cfTaskWait cleanupEntered
  let probe ← LeanIn.Task.Async.spawn (do
    cfTaskSignal probeStarted
    let r ← LeanIn.Task.Task.awaitCleanup h
    monadLift (probeOutcome.set (some r) : IO Unit)
    pure ())
  cfTaskWait probeStarted
  let cellBefore ← monadLift (LeanIn.Task.Join.value? h.cell : IO (Option (Except IO.Error Unit)))
  let probeBefore ← monadLift (LeanIn.Task.Join.value? probe.cell : IO (Option Unit))
  cfTaskSignal cleanupGate
  let _ ← LeanIn.Task.Async.await probe
  let cleanupRes ← monadLift (probeOutcome.get : IO (Option (Except IO.Error Unit)))
  let handleRes ← LeanIn.Task.Async.await h
  let cleanupCountV ← monadLift (cleanupCount.get : IO Nat)
  let cleanupKind := match cleanupRes with
    | some r => ch3ExceptKind r
    | none => "pending"
  let cleanupText := match cleanupRes with
    | some r => ch3ExceptText r
    | none => "-"
  let recordLine :=
    s!"record:cancelhandler|case=CH3|phase=c-finalizer-ok" ++
    s!"|cellBeforeRelease={if cellBefore.isNone then "pending" else "settled"}" ++
    s!"|cleanupBeforeRelease={if probeBefore.isNone then "pending" else "settled"}" ++
    s!"|cleanupCount={cleanupCountV}|cleanupOutcome={cleanupKind}|cleanupError={chField cleanupText}" ++
    s!"|handleOutcome={ch3ExceptKind handleRes}|handleError={chField (ch3ExceptText handleRes)}" ++
    s!"|lateCleanupCount={cleanupCountV}"
  pure recordLine

private def ch3PhaseCOnCancel : LeanIn.Task.Async String := do
  let bodyStarted ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupEntered ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupGate ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let probeStarted ← monadLift (LeanIn.Task.Sync.Channel.new Unit 1)
  let cleanupCount ← monadLift (IO.mkRef (0 : Nat))
  let cancelErr ← monadLift (IO.mkRef (none : Option String))
  let probeOutcome ← monadLift (IO.mkRef (none : Option (Except IO.Error Unit)))
  let cancelDoneCell ← monadLift (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let cancelDoneTok ← monadLift LeanIn.Task.Cancel.new
  let sharedPush ← LeanIn.Task.Async.resumeShared
  let h ← LeanIn.Task.Async.spawn (do
    cfTaskSignal bodyStarted
    let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
    pure (Except.ok () : Except IO.Error Unit))
  cfTaskWait bodyStarted
  let cleanup : LeanIn.Task.Async Unit := do
    cfTaskSignal cleanupEntered
    cfTaskWait cleanupGate
    monadLift (cleanupCount.modify (· + 1) : IO Unit)
    monadLift (throw (IO.userError "ch3: cleanup failed") : IO Unit)
  let accepted ← LeanIn.Task.Task.onCancel h cleanup
  let cancelThread ← monadLift (IO.asTask (do
    try
      LeanIn.Task.Task.cancel h sharedPush
        (Except.error (IO.userError "ch3: c-oncancel cancelled") : Except IO.Error Unit)
    catch e => cancelErr.set (some (toString e))
    let _ ← LeanIn.Task.Join.resolveFirst? cancelDoneCell sharedPush ()
    pure ()) _root_.Task.Priority.dedicated)
  let _ ← LeanIn.Task.Async.await (⟨cancelDoneCell, cancelDoneTok⟩ : LeanIn.Task.Task Unit)
  let _ ← monadLift (IO.wait cancelThread : IO (Except IO.Error Unit))
  match ← monadLift (cancelErr.get : IO (Option String)) with
  | some e => monadLift (throw (IO.userError s!"ch3: c-oncancel cancel thread failed: {e}") : IO Unit)
  | none => pure ()
  cfTaskWait cleanupEntered
  let probe ← LeanIn.Task.Async.spawn (do
    cfTaskSignal probeStarted
    let r ← LeanIn.Task.Task.awaitCleanup h
    monadLift (probeOutcome.set (some r) : IO Unit)
    pure ())
  cfTaskWait probeStarted
  let cellBefore ← monadLift (LeanIn.Task.Join.value? h.cell : IO (Option (Except IO.Error Unit)))
  let probeBefore ← monadLift (LeanIn.Task.Join.value? probe.cell : IO (Option Unit))
  cfTaskSignal cleanupGate
  let _ ← LeanIn.Task.Async.await probe
  let cleanupRes ← monadLift (probeOutcome.get : IO (Option (Except IO.Error Unit)))
  let handleRes ← LeanIn.Task.Async.await h
  let cleanupCountV ← monadLift (cleanupCount.get : IO Nat)
  let cleanupKind := match cleanupRes with
    | some r => ch3ExceptKind r
    | none => "pending"
  let cleanupText := match cleanupRes with
    | some r => ch3ExceptText r
    | none => "-"
  let separation := ch3ExceptKind handleRes == "userError" && cleanupKind == "userError"
  let recordLine :=
    s!"record:cancelhandler|case=CH3|phase=c-oncancel-fail|accepted={chBool accepted}" ++
    s!"|cellBeforeRelease={if cellBefore.isNone then "pending" else "settled"}" ++
    s!"|cleanupBeforeRelease={if probeBefore.isNone then "pending" else "settled"}" ++
    s!"|cleanupCount={cleanupCountV}|cleanupOutcome={cleanupKind}|cleanupError={chField cleanupText}" ++
    s!"|handleOutcome={ch3ExceptKind handleRes}|handleError={chField (ch3ExceptText handleRes)}" ++
    s!"|separation={chBool separation}|lateCleanupCount={cleanupCountV}"
  pure recordLine

private def ch3PhaseD : IO String := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let hooks ← Runtime.Hooks.new
  let lineRef ← IO.mkRef "-"
  let stepStarted ← parkedLaneNewGate
  let cleanupEntered ← parkedLaneNewGate
  let cleanupGate ← parkedLaneNewGate
  let cleanupDone ← parkedLaneNewGate
  let cancelGo ← parkedLaneNewGate
  let cancelDone ← parkedLaneNewGate
  let watcherStarted ← parkedLaneNewGate
  let exitDone ← parkedLaneNewGate
  let cleanups ← IO.mkRef (0 : Nat)
  let exitResult ← Std.Mutex.new (none : Option (Runtime.ParkedLane.Exit Nat))
  let program : LeanIn.Task.EAsync IO.Error Unit := do
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let step : LeanIn.Task.Task Unit → Nat →
        LeanIn.Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a =>
        LeanIn.Task.Async.«finally»
          (do
            if a == 1 then
              monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) stepStarted : BaseIO Unit)
              let _ ← (Runtime.Time.never : LeanIn.Task.Async Unit)
              pure ()
            pure (Except.ok (Runtime.ParkedLane.Step.continue a) :
              Except IO.Error (Runtime.ParkedLane.Step Nat Nat)))
          (do
            monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cleanupEntered : BaseIO Unit)
            let _ ← Runtime.Leaf.awaitPromiseE hooks cleanupGate
            monadLift (cleanups.modify (· + 1) : IO Unit)
            monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cleanupDone : BaseIO Unit))
    let lane ← Runtime.ParkedLane.attach h step
    let r1 ← LeanIn.Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 1)
    let t1 ← parkedLaneRequireOffered r1 "CH3 phase d setup: offer 1"
    let _ ← Runtime.Leaf.awaitPromiseE hooks stepStarted
    let exitWatcher : LeanIn.Task.Async Unit := do
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) watcherStarted : BaseIO Unit)
      let ex ← Runtime.ParkedLane.Lane.awaitExit lane
      monadLift (exitResult.atomically do set (some ex) : IO Unit)
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) exitDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 exitWatcher)
    let _ ← Runtime.Leaf.awaitPromiseE hooks watcherStarted
    let reason : IO.Error := .userError "ch3-cancel-reason"
    let canceller : LeanIn.Task.Async Unit := do
      let _ ← Runtime.Leaf.awaitPromiseE hooks cancelGo
      monadLift (Runtime.ParkedLane.Home.cancel h reason : IO Unit)
      monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) cancelDone : BaseIO Unit)
    let _ ← monadLift (parkedLaneStartOn e 1 canceller)
    monadLift (parkedLaneResolve cancelGo : IO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks cancelDone
    let _ ← Runtime.Leaf.awaitPromiseE hooks cleanupEntered
    let t1Obs ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t1)
    let exitBefore ← monadLift (show IO Bool from exitResult.atomically do return (← get).isNone)
    let cleanupsBefore ← monadLift (show IO Nat from cleanups.get)
    monadLift (parkedLaneResolve cleanupGate : IO Unit)
    let _ ← Runtime.Leaf.awaitPromiseE hooks cleanupDone
    let _ ← Runtime.Leaf.awaitPromiseE hooks exitDone
    let exitObs ← monadLift (show IO (Option (Runtime.ParkedLane.Exit Nat))
      from exitResult.atomically do get)
    let exitText := match exitObs with
      | some ex => parkedLaneExitText ex
      | none => "pending"
    let reasonObserved := exitText.contains "ch3-cancel-reason"
    monadLift (Runtime.ParkedLane.Home.cancel h (.userError "ch3-second-cancel") : IO Unit)
    let exitAgain ← monadLift (show IO (Option (Runtime.ParkedLane.Exit Nat))
      from exitResult.atomically do get)
    let exitAgainText := match exitAgain with
      | some ex => parkedLaneExitText ex
      | none => "pending"
    let t1Again ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await t1)
    let cleanupsAfter ← monadLift (show IO Nat from cleanups.get)
    let t1Text := parkedLaneTicketText t1Obs
    let recordLine :=
      s!"record:cancelhandler|case=CH3|phase=d" ++
      s!"|cleanupEntered=yes|cleanupsBeforeRelease={cleanupsBefore}" ++
      s!"|exitPendingBeforeRelease={chBool exitBefore}" ++
      s!"|ticketBeforeRelease={chField t1Text}|ticketKind={parkedLaneTicketKind t1Obs}" ++
      s!"|exit={chField exitText}|exitHasReason={chBool reasonObserved}" ++
      s!"|exitAgain={chField exitAgainText}|exitSame={chBool (exitText == exitAgainText)}" ++
      s!"|ticketRepeatSame={chBool (t1Text == parkedLaneTicketText t1Again)}" ++
      s!"|cleanupCount={cleanupsAfter}"
    monadLift (show IO Unit from lineRef.set recordLine)
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ => throw (IO.userError s!"CH3 phase d: carrier join failed: {je}")
  | none, .error err => throw (IO.userError s!"CH3 phase d: phase failed: {err}")
  | none, .ok () => lineRef.get

/-- **CH3 observation mode.** Prints phase (a) mirrored delivery/retirement, phase (b) raw withdrawal and late
completion, phase (c) gated counted cleanup and failure separation, and phase (d) ParkedLane cancellation
composition, each as a `record:cancelhandler|case=CH3|...` line. -/
private def cancelHandlerCH3 : IO UInt32 := do
  IO.println (← ch3PhaseA true)
  IO.println (← ch3PhaseA false)
  IO.println (← ch3PhaseB)
  let e1 ← Sched.Executor.new LeanIn.Task.Item 256 1
  IO.println (← Runtime.run e1 (ch3PhaseCFinalizer : LeanIn.Task.Async String))
  let e2 ← Sched.Executor.new LeanIn.Task.Item 256 1
  IO.println (← Runtime.run e2 (ch3PhaseCOnCancel : LeanIn.Task.Async String))
  IO.println (← ch3PhaseD)
  return 0

/-! ## Drain combinator (`--drain-combinator DR1|DR2|DR3|DR4|DR5|DR6|DR7|DR8`)

Public-boundary observations of `LeanIn.Runtime.Drain` and its `ParkedLane` and `Service` compositions. DR1
covers stop-accept, refusal, duplicate settlement, the close wait and idempotent close; DR2 the completion
branch of the timeout policy with a `HarnessClock` and timer retirement; DR3 the deadline branch with a cancel
action settling outside the lock; DR4 abort with refusal and cancel-failure accounting; DR5 a captured-lane
close-drain composition; DR6 a captured-lane timeout composition with `Home.cancel` as the registered cancel
action; DR7 `Service.drainWith` timeout cancellation of a stop-aware handler beside a complete fast request;
and DR8 `Service.drainWith` waiting for an uncancellable publication after the deadline. Each invocation prints
one `record:draincombinator|case=<DRn>|...` line with fixed field order; all actors use public APIs, local
executors, `IO.Promise`/channel gates and `HarnessClock` only, with no live clock or network. -/

private def drainKindText : Runtime.Drain.CloseKind → String
  | .closed => "closed"
  | .timedOut => "timedOut"
  | .aborted => "aborted"

private def drainReportTail (r : Runtime.Drain.Report) : String :=
  s!"kind={drainKindText r.kind}|accepted={r.accepted}|settled={r.settled}" ++
  s!"|cancelRequested={r.cancelRequested}|cancelFailures={r.cancelFailures}"

private def drainTicketOf (adm : Runtime.Drain.Admission) (what : String) :
    Task.EAsync IO.Error Runtime.Drain.Ticket :=
  match adm with
  | .accepted t => pure t
  | .refused => throw (IO.userError s!"{what}: Drain.admit refused")

private def drainAwaitClose (d : Runtime.Drain) (policy : Runtime.Drain.Policy) :
    Task.EAsync IO.Error Runtime.Drain.Report :=
  Task.EAsync.ofAsync (Runtime.Drain.close d policy)

private def drainGateNew : IO (Task.Sync.Channel Nat) :=
  Task.Sync.Channel.new Nat 1

private def drainGateMarker (gate : Task.Sync.Channel Nat) : Task.EAsync IO.Error Unit := do
  let push ← Task.EAsync.ofAsync Task.Async.push
  let _ ← monadLift (Task.Sync.Channel.trySend gate 1 push)
  pure ()

private def drainGateAwait (gate : Task.Sync.Channel Nat) : Task.EAsync IO.Error Unit := do
  let r ← Task.EAsync.ofAsync (Task.Sync.Channel.recv gate)
  match r with
  | .value _ => pure ()
  | _ => throw (IO.userError "drain gate: the marker channel closed")

private def drainOfferOf {β : Type} (r : Runtime.ParkedLane.OfferResult β) (what : String) :
    Task.EAsync IO.Error (Runtime.ParkedLane.Ticket β) :=
  match r with
  | .offered t => pure t
  | _ => throw (IO.userError s!"{what}: ParkedLane offer refused")

private def drainParkedWaiter (dt : Runtime.Drain.Ticket) (pt : Runtime.ParkedLane.Ticket Nat) :
    Task.EAsync IO.Error (Except IO.Error Nat × Bool × Bool) := do
  let r ← parkedLaneObserve (Runtime.ParkedLane.Ticket.await pt)
  let first ← monadLift (Runtime.Drain.Ticket.settle dt)
  let again ← monadLift (Runtime.Drain.Ticket.settle dt)
  pure (r, first, again)

/-- **DR1 — stop-accept, refusal, duplicate settlement, close wait and idempotent close.** Three tickets are
admitted; admission stops and one further `admit` is refused; ticket 1 settles twice; `close .settle` starts
with tickets 2 and 3 unsettled and a channel-marker fence shows it is still unresolved; the remaining tickets
settle; close reports `.closed` and a repeated close returns the same report; a late settlement is `false`. -/
private def drainDR1 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.EAsync IO.Error String := do
    let d ← monadLift (Runtime.Drain.new : IO Runtime.Drain)
    let cancelCalls ← monadLift (Std.Mutex.new (0 : Nat))
    let onCancel : IO Unit := cancelCalls.atomically do modify (· + 1)
    let t1 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR1 setup: admit 1"
    let t2 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR1 setup: admit 2"
    let t3 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR1 setup: admit 3"
    monadLift (Runtime.Drain.stopAccepting d)
    let afterStop ← monadLift (Runtime.Drain.admit d onCancel)
    let refused := match afterStop with
      | .refused => true
      | .accepted _ => false
    let s1First ← monadLift (Runtime.Drain.Ticket.settle t1)
    let s1Again ← monadLift (Runtime.Drain.Ticket.settle t1)
    let gate ← monadLift (drainGateNew : IO (Task.Sync.Channel Nat))
    -- Local spawns take the worker's LIFO slot, displacing the earlier task to the ring: spawn the gate
    -- marker first so the close child holds the slot and its first step runs before the marker wakes us.
    let _ ← Task.MonadAsync.spawn (drainGateMarker gate)
    let closeHandle ← Task.MonadAsync.spawn
      (Task.EAsync.ofAsync (Runtime.Drain.close d .settle))
    drainGateAwait gate
    let closePending ← monadLift (show IO Bool from do
      return (← Task.Join.value? closeHandle.cell).isNone)
    let s2First ← monadLift (Runtime.Drain.Ticket.settle t2)
    let s3First ← monadLift (Runtime.Drain.Ticket.settle t3)
    let report ← Task.MonadAwait.await closeHandle
    let report2 ← drainAwaitClose d .settle
    let lateSettle ← monadLift (Runtime.Drain.Ticket.settle t3)
    let cancels ← monadLift (parkedLaneGet cancelCalls)
    return (s!"record:draincombinator|case=DR1" ++
      s!"|stopped={parkedLaneBoolText refused}" ++
      s!"|refused={parkedLaneBoolText refused}" ++
      s!"|acceptedAfterRefusal={report.accepted}" ++
      s!"|settle1First={parkedLaneBoolText s1First}" ++
      s!"|settle1Again={parkedLaneBoolText s1Again}" ++
      s!"|closeBeforeLastSettle={parkedLaneBoolText closePending}" ++
      s!"|settle2First={parkedLaneBoolText s2First}" ++
      s!"|settle3First={parkedLaneBoolText s3First}" ++
      s!"|closeAgainSame={parkedLaneBoolText (report == report2)}" ++
      s!"|lateSettle={parkedLaneBoolText lateSettle}" ++
      s!"|cancelCalls={cancels}" ++
      s!"|{drainReportTail report}")
  let result ← try
      Runtime.run e program
    catch err => pure (.error (IO.userError (toString err)))
  match result with
  | .ok line =>
      IO.println line
      return 0
  | .error err =>
      IO.println s!"draincombinator|case=DR1|setupError={parkedLaneField (toString err)}"
      return 2

/-- **DR2 — timeout policy completion branch.** Two tickets are admitted; `close .cancelAfter clock 10` arms
the harness timer; both tickets settle before the clock advances; the timer is retired and the advance sees
nothing pending, so the report is `.closed` with no cancel call. -/
private def drainDR2 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.EAsync IO.Error String := do
    let d ← monadLift (Runtime.Drain.new : IO Runtime.Drain)
    let cancelCalls ← monadLift (Std.Mutex.new (0 : Nat))
    let onCancel : IO Unit := cancelCalls.atomically do modify (· + 1)
    let t1 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR2 setup: admit 1"
    let t2 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR2 setup: admit 2"
    let gate ← monadLift (drainGateNew : IO (Task.Sync.Channel Nat))
    -- The marker goes first; the close child takes the LIFO slot, so its step arms the timer before the
    -- marker wakes the parent.
    let _ ← Task.MonadAsync.spawn (drainGateMarker gate)
    let closeHandle ← Task.MonadAsync.spawn
      (Task.EAsync.ofAsync
        (Runtime.Drain.close d (.cancelAfter clock (Std.Time.Millisecond.Offset.ofNat 10))))
    drainGateAwait gate
    let pendingArmed ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let s1 ← monadLift (Runtime.Drain.Ticket.settle t1)
    let s2 ← monadLift (Runtime.Drain.Ticket.settle t2)
    let report ← Task.MonadAwait.await closeHandle
    let pendingAfter ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let advanced ← monadLift (Runtime.HarnessClock.advance hc : IO Bool)
    let now ← monadLift (Runtime.HarnessClock.now hc : IO Nat)
    let cancels ← monadLift (parkedLaneGet cancelCalls)
    return (s!"record:draincombinator|case=DR2" ++
      s!"|timerArmed={parkedLaneBoolText (pendingArmed == 1)}" ++
      s!"|timerPendingBefore={pendingArmed}" ++
      s!"|timerPendingAfter={pendingAfter}" ++
      s!"|advanced={parkedLaneBoolText advanced}" ++
      s!"|clockNow={now}" ++
      s!"|settle1={parkedLaneBoolText s1}" ++
      s!"|settle2={parkedLaneBoolText s2}" ++
      s!"|cancelCalls={cancels}" ++
      s!"|{drainReportTail report}")
  let result ← try
      Runtime.runVirtual hc e program
    catch err => pure (.error (IO.userError (toString err)))
  match result with
  | .ok line =>
      IO.println line
      return 0
  | .error err =>
      IO.println s!"draincombinator|case=DR2|setupError={parkedLaneField (toString err)}"
      return 2

/-- **DR3 — timeout policy cancellation branch.** Two tickets are admitted; ticket 1 settles before the
deadline and ticket 2 is held. `close .cancelAfter clock 10` arms the harness timer, the clock advances to
the deadline, and the held ticket's registered cancel action records its call and settles the ticket outside
the lock, returning `true`; the report is `.timedOut` with one requested cancel and a repeat settle is
`false`. -/
private def drainDR3 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.EAsync IO.Error String := do
    let d ← monadLift (Runtime.Drain.new : IO Runtime.Drain)
    let cancelCalls ← monadLift (Std.Mutex.new (0 : Nat))
    let t2Slot ← monadLift (Std.Mutex.new (none : Option Runtime.Drain.Ticket))
    let cancelSettle ← monadLift (Std.Mutex.new (none : Option Bool))
    let onCancel1 : IO Unit := cancelCalls.atomically do modify (· + 1)
    let onCancel2 : IO Unit := do
      cancelCalls.atomically do modify (· + 1)
      match ← parkedLaneGet t2Slot with
      | some t2 =>
          let ok ← Runtime.Drain.Ticket.settle t2
          parkedLaneSet cancelSettle (some ok)
      | none => pure ()
    let t1 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel1)) "DR3 setup: admit 1"
    let t2 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel2)) "DR3 setup: admit 2"
    monadLift (parkedLaneSet t2Slot (some t2))
    let s1 ← monadLift (Runtime.Drain.Ticket.settle t1)
    let gate ← monadLift (drainGateNew : IO (Task.Sync.Channel Nat))
    let _ ← Task.MonadAsync.spawn (drainGateMarker gate)
    let closeHandle ← Task.MonadAsync.spawn
      (Task.EAsync.ofAsync
        (Runtime.Drain.close d (.cancelAfter clock (Std.Time.Millisecond.Offset.ofNat 10))))
    drainGateAwait gate
    let pendingBefore ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let advanced ← monadLift (Runtime.HarnessClock.advance hc : IO Bool)
    let report ← Task.MonadAwait.await closeHandle
    let pendingAfter ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let now ← monadLift (Runtime.HarnessClock.now hc : IO Nat)
    let repeatSettle ← monadLift (Runtime.Drain.Ticket.settle t2)
    let cancels ← monadLift (parkedLaneGet cancelCalls)
    let settleResult? ← monadLift (parkedLaneGet cancelSettle)
    let cancelSettleText := match settleResult? with
      | some true => "yes"
      | some false => "no"
      | none => "none"
    return (s!"record:draincombinator|case=DR3" ++
      s!"|timerArmed={parkedLaneBoolText (pendingBefore == 1)}" ++
      s!"|settle1Before={parkedLaneBoolText s1}" ++
      s!"|advanced={parkedLaneBoolText advanced}" ++
      s!"|clockNow={now}" ++
      s!"|timerPendingAfter={pendingAfter}" ++
      s!"|cancelCalls={cancels}" ++
      s!"|cancelSettle={cancelSettleText}" ++
      s!"|settleRepeat={parkedLaneBoolText repeatSettle}" ++
      s!"|{drainReportTail report}")
  let result ← try
      Runtime.runVirtual hc e program
    catch err => pure (.error (IO.userError (toString err)))
  match result with
  | .ok line =>
      IO.println line
      return 0
  | .error err =>
      IO.println s!"draincombinator|case=DR3|setupError={parkedLaneField (toString err)}"
      return 2

/-- **DR4 — abort path, refusal and cancel-failure accounting.** Two tickets are admitted and one further
admit after `stopAccepting` is refused. `close .abort` requests both cancellations: one settles normally, one
settles and then throws, which is counted in `cancelFailures` without aborting the close. The report is
`.aborted` with both tickets settled exactly once, a repeated close returns the same report, and duplicate
settlements are `false`. -/
private def drainDR4 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.EAsync IO.Error String := do
    let d ← monadLift (Runtime.Drain.new : IO Runtime.Drain)
    let cancelCalls ← monadLift (Std.Mutex.new (0 : Nat))
    let t1Slot ← monadLift (Std.Mutex.new (none : Option Runtime.Drain.Ticket))
    let t2Slot ← monadLift (Std.Mutex.new (none : Option Runtime.Drain.Ticket))
    let settle1Ref ← monadLift (Std.Mutex.new true)
    let settle2Ref ← monadLift (Std.Mutex.new true)
    let onCancel1 : IO Unit := do
      cancelCalls.atomically do modify (· + 1)
      match ← parkedLaneGet t1Slot with
      | some t1 =>
          let ok ← Runtime.Drain.Ticket.settle t1
          parkedLaneSet settle1Ref ok
      | none => pure ()
    let onCancel2 : IO Unit := do
      cancelCalls.atomically do modify (· + 1)
      match ← parkedLaneGet t2Slot with
      | some t2 =>
          let ok ← Runtime.Drain.Ticket.settle t2
          parkedLaneSet settle2Ref ok
          throw (IO.userError "dr4-cancel-failure")
      | none => pure ()
    let t1 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel1)) "DR4 setup: admit 1"
    let t2 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel2)) "DR4 setup: admit 2"
    monadLift (parkedLaneSet t1Slot (some t1))
    monadLift (parkedLaneSet t2Slot (some t2))
    monadLift (Runtime.Drain.stopAccepting d)
    let afterStop ← monadLift (Runtime.Drain.admit d (pure ()))
    let refused := match afterStop with
      | .refused => true
      | .accepted _ => false
    let report ← drainAwaitClose d .abort
    let report2 ← drainAwaitClose d .settle
    let again1 ← monadLift (Runtime.Drain.Ticket.settle t1)
    let again2 ← monadLift (Runtime.Drain.Ticket.settle t2)
    let cancels ← monadLift (parkedLaneGet cancelCalls)
    let s1InCancel ← monadLift (parkedLaneGet settle1Ref)
    let s2InCancel ← monadLift (parkedLaneGet settle2Ref)
    return (s!"record:draincombinator|case=DR4" ++
      s!"|stopped={parkedLaneBoolText refused}" ++
      s!"|refused={parkedLaneBoolText refused}" ++
      s!"|acceptedAfterRefusal={report.accepted}" ++
      s!"|cancelCalls={cancels}" ++
      s!"|cancelSettle1={parkedLaneBoolText s1InCancel}" ++
      s!"|cancelSettle2={parkedLaneBoolText s2InCancel}" ++
      s!"|settleAgain1={parkedLaneBoolText again1}" ++
      s!"|settleAgain2={parkedLaneBoolText again2}" ++
      s!"|closeAgainSame={parkedLaneBoolText (report == report2)}" ++
      s!"|{drainReportTail report}")
  let result ← try
      Runtime.run e program
    catch err => pure (.error (IO.userError (toString err)))
  match result with
  | .ok line =>
      IO.println line
      return 0
  | .error err =>
      IO.println s!"draincombinator|case=DR4|setupError={parkedLaneField (toString err)}"
      return 2

/-- **DR5 — ParkedLane close-drain composition on a captured lane.** Two items are admitted through the
Drain gate and offered to a fresh capacity-2 home; each item's waiter awaits its parked ticket and settles its
Drain ticket once (a repeat settle is `false`); admission stops and the home closes; the captured lane runs
both items, `Drain.close .settle` reports `.closed` with both tickets counted, and `Lane.awaitExit` reports
`.closed` stably. -/
private def drainDR5 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let stepLog ← Std.Mutex.new ([] : List (Nat × Nat × Nat))
  let cancelCalls ← Std.Mutex.new (0 : Nat)
  let program : Task.EAsync IO.Error String := do
    let d ← monadLift (Runtime.Drain.new : IO Runtime.Drain)
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let onCancel : IO Unit := do
      cancelCalls.atomically do modify (· + 1)
      Runtime.ParkedLane.Home.cancel h (.userError "dr5-cancel-reason")
    let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => do
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        let out := a * 10 + 1
        monadLift (parkedLaneAppendLog stepLog (a, out, tid))
        pure (Runtime.ParkedLane.Step.continue out)
    let lane ← Runtime.ParkedLane.attach h step
    let dt10 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR5 setup: admit 10"
    let pt10 ← drainOfferOf (← monadLift (Runtime.ParkedLane.Home.tryOffer h 10))
      "DR5 setup: offer 10"
    let w10 ← Task.MonadAsync.spawn (drainParkedWaiter dt10 pt10)
    let dt20 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR5 setup: admit 20"
    let pt20 ← drainOfferOf (← monadLift (Runtime.ParkedLane.Home.tryOffer h 20))
      "DR5 setup: offer 20"
    let w20 ← Task.MonadAsync.spawn (drainParkedWaiter dt20 pt20)
    monadLift (Runtime.Drain.stopAccepting d)
    let afterStop ← monadLift (Runtime.Drain.admit d onCancel)
    let refused := match afterStop with
      | .refused => true
      | .accepted _ => false
    monadLift (Runtime.ParkedLane.Home.close h)
    let report ← drainAwaitClose d .settle
    let ex1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let ex2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let res10 ← Task.MonadAwait.await w10
    let res20 ← Task.MonadAwait.await w20
    let (r10, first10, again10) := res10
    let (r20, first20, again20) := res20
    let logs : List (Nat × Nat × Nat) ← monadLift (parkedLaneGet stepLog)
    let inputs := logs.map (fun r => r.1)
    let outs := logs.map (fun r => r.2.1)
    let tids := logs.map (fun r => r.2.2)
    let ownerTid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
    let ticketVals : List Nat := [r10, r20].filterMap (fun r =>
      match r with
      | .ok v => some v
      | .error _ => none)
    let valuesMatch := ticketVals == inputs.map (fun a => a * 10 + 1) && outs == ticketVals
    let cancels ← monadLift (parkedLaneGet cancelCalls)
    let exitText := parkedLaneExitText ex1
    let exitAgainText := parkedLaneExitText ex2
    return (s!"record:draincombinator|case=DR5" ++
      s!"|stopped={parkedLaneBoolText refused}" ++
      s!"|refused={parkedLaneBoolText refused}" ++
      s!"|acceptedAfterRefusal={report.accepted}" ++
      s!"|itemInputs={parkedLaneNatList inputs}|itemValues={parkedLaneNatList outs}" ++
      s!"|ticketValues={parkedLaneTicketText r10},{parkedLaneTicketText r20}" ++
      s!"|valuesMatchInputs={parkedLaneBoolText valuesMatch}" ++
      s!"|drainSettleFirst={parkedLaneBoolText first10},{parkedLaneBoolText first20}" ++
      s!"|drainSettleAgain={parkedLaneBoolText again10},{parkedLaneBoolText again20}" ++
      s!"|ownerTid={ownerTid}|stepTids={parkedLaneNatList tids}" ++
      s!"|allStepTidsOwner={parkedLaneBoolText (tids.all (fun t => t == ownerTid))}" ++
      s!"|cancelCalls={cancels}" ++
      s!"|exit={exitText}|exitAgain={exitAgainText}" ++
      s!"|exitSame={parkedLaneBoolText (exitText == exitAgainText)}" ++
      s!"|{drainReportTail report}")
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok line => pure (.ok line : Except String String)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"draincombinator|case=DR5|setupError=carrier join: {parkedLaneField je}"
      return 2
  | none, .ok line =>
      IO.println line
      return 0
  | none, .error err =>
      IO.println s!"draincombinator|case=DR5|setupError={parkedLaneField err}"
      return 2

/-- **DR6 — ParkedLane timeout composition with `Home.cancel` as the registered cancel action.** A
capacity-2 home holds one in-flight gated step and one queued item, each with a Drain ticket whose cancel
action is `Home.cancel h reason`. `close .cancelAfter clock 10` arms the harness timer; advancing to the
deadline invokes the cancel action, which cancels the lane with the named reason and settles both parked
tickets once; each item waiter settles its Drain ticket once. The report is `.timedOut` counting both
accepted items and both requested cancels, and the lane exits `.cancelled reason`. -/
private def drainDR6 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let hooks ← Runtime.Hooks.new
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let stepLog ← Std.Mutex.new ([] : List (Nat × Nat × Nat))
  let cancelCalls ← Std.Mutex.new (0 : Nat)
  let step10Started ← parkedLaneNewGate
  let step10Release ← parkedLaneNewGate
  let reason : IO.Error := .userError "dr6-cancel-reason"
  let program : Task.EAsync IO.Error String := do
    let d ← monadLift (Runtime.Drain.new : IO Runtime.Drain)
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 2)
    let onCancel : IO Unit := do
      cancelCalls.atomically do modify (· + 1)
      Runtime.ParkedLane.Home.cancel h reason
    let step : Task.Task Unit → Nat → Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ a => do
        let tid ← monadLift (show IO Nat from do return (← IO.getTID).toNat)
        let out := a * 10 + 1
        monadLift (parkedLaneAppendLog stepLog (a, out, tid))
        if a == 10 then
          monadLift (IO.Promise.resolve (.ok () : Except IO.Error Unit) step10Started : BaseIO Unit)
          let _ ← Runtime.Leaf.awaitPromiseE hooks step10Release
          pure ()
        else pure ()
        pure (Runtime.ParkedLane.Step.continue out)
    let lane ← Runtime.ParkedLane.attach h step
    let dt10 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR6 setup: admit 10"
    let pt10 ← drainOfferOf (← monadLift (Runtime.ParkedLane.Home.tryOffer h 10))
      "DR6 setup: offer 10"
    let w10 ← Task.MonadAsync.spawn (drainParkedWaiter dt10 pt10)
    let _ ← Runtime.Leaf.awaitPromiseE hooks step10Started
    let dt20 ← drainTicketOf (← monadLift (Runtime.Drain.admit d onCancel)) "DR6 setup: admit 20"
    let pt20 ← drainOfferOf (← monadLift (Runtime.ParkedLane.Home.tryOffer h 20))
      "DR6 setup: offer 20"
    let w20 ← Task.MonadAsync.spawn (drainParkedWaiter dt20 pt20)
    let gate ← monadLift (drainGateNew : IO (Task.Sync.Channel Nat))
    let _ ← Task.MonadAsync.spawn (drainGateMarker gate)
    let closeHandle ← Task.MonadAsync.spawn
      (Task.EAsync.ofAsync
        (Runtime.Drain.close d (.cancelAfter clock (Std.Time.Millisecond.Offset.ofNat 10))))
    drainGateAwait gate
    let pendingBefore ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let advanced ← monadLift (Runtime.HarnessClock.advance hc : IO Bool)
    let report ← Task.MonadAwait.await closeHandle
    let ex1 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let ex2 ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    monadLift (parkedLaneResolve step10Release)
    let res10 ← Task.MonadAwait.await w10
    let res20 ← Task.MonadAwait.await w20
    let (r10, first10, again10) := res10
    let (r20, first20, again20) := res20
    let logs : List (Nat × Nat × Nat) ← monadLift (parkedLaneGet stepLog)
    let inputs := logs.map (fun r => r.1)
    let outs := logs.map (fun r => r.2.1)
    let cancels ← monadLift (parkedLaneGet cancelCalls)
    let exitText := parkedLaneExitText ex1
    let exitAgainText := parkedLaneExitText ex2
    let t10Text := parkedLaneTicketText r10
    let t20Text := parkedLaneTicketText r20
    let reasonPresent := exitText.contains "dr6-cancel-reason"
    let ticketsHaveReason := t10Text.contains "dr6-cancel-reason" &&
      t20Text.contains "dr6-cancel-reason"
    return (s!"record:draincombinator|case=DR6" ++
      s!"|timerArmed={parkedLaneBoolText (pendingBefore == 1)}" ++
      s!"|advanced={parkedLaneBoolText advanced}" ++
      s!"|inFlightTicket={t10Text}|queuedTicket={t20Text}" ++
      s!"|ticketsHaveReason={parkedLaneBoolText ticketsHaveReason}" ++
      s!"|drainSettleFirst={parkedLaneBoolText first10},{parkedLaneBoolText first20}" ++
      s!"|drainSettleAgain={parkedLaneBoolText again10},{parkedLaneBoolText again20}" ++
      s!"|stepInputs={parkedLaneNatList inputs}|stepValues={parkedLaneNatList outs}" ++
      s!"|cancelCalls={cancels}" ++
      s!"|exit={exitText}|exitAgain={exitAgainText}" ++
      s!"|exitSame={parkedLaneBoolText (exitText == exitAgainText)}" ++
      s!"|reasonPresent={parkedLaneBoolText reasonPresent}" ++
      s!"|{drainReportTail report}")
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok line => pure (.ok line : Except String String)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"draincombinator|case=DR6|setupError=carrier join: {parkedLaneField je}"
      return 2
  | none, .ok line =>
      IO.println line
      return 0
  | none, .error err =>
      IO.println s!"draincombinator|case=DR6|setupError={parkedLaneField err}"
      return 2

private def drainNatLogText (xs : List Nat) : String :=
  "[" ++ String.intercalate "," (xs.map toString) ++ "]"

private def drainNewTask (α : Type) : IO (Task.Task α) := do
  let cell ← Task.Join.new (α := α)
  let token ← Task.Cancel.new
  return ⟨cell, token⟩

private def drainFaultTag : LeanIn.Async.Service.Fault IO.Error → String
  | .handler _ => "handler"
  | .publish _ => "publish"

/-- The DR7 handler body: request 1 answers immediately; request 2 signals its start, parks on its entry's
stop handle, and after cancellation resumes one post-await step and returns (which the cancelled entry drops). -/
async def drainDR7StopHandler (u : Unit) (push : Task.Item → BaseIO Unit)
    (stop : Task.Task Unit) (heldStarted : IO.Promise (Except IO.Error Unit))
    (heldPostSteps : Std.Mutex Nat) (payload : Nat) : Nat := do
  if payload == 2 then
    let _started : Unit := await (LeanIn.Async.awaitOp push (Task.Async.ofIO (parkedLaneResolve heldStarted)))
    let _stopped : Unit := await (LeanIn.Async.awaitOp push (Task.Async.await stop))
    let _post : Unit := await (LeanIn.Async.awaitOp push (Task.Async.ofIO (do
      heldPostSteps.atomically do modify (· + 1))))
    return 202
  else
    return 101

/-- **DR7 — `Service.drainWith` timeout cancellation of a stop-aware handler beside a completed request.**
A service accepts one fast request and one stop-aware request parked on its stop handle; after the fast answer
publishes and the held handler is observed waiting, `drainWith (.cancelAfter clock 10)` arms the harness timer
and the clock advances to its deadline. The timeout invokes the entry's registered `Entry.cancel`: the held
handler resumes, returns and publishes nothing, the fast request remains published once, and the report counts
two accepted and settled entries with one requested cancellation. -/
private def drainDR7 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let hooks ← Runtime.Hooks.new
  let published ← Std.Mutex.new ([] : List Nat)
  let faults ← Std.Mutex.new ([] : List String)
  let heldPostSteps ← Std.Mutex.new (0 : Nat)
  let heldRetired ← Std.Mutex.new false
  let fastPublished ← parkedLaneNewGate
  let heldStarted ← parkedLaneNewGate
  let heldRetiredPromise ← parkedLaneNewGate
  let handler : LeanIn.Async.Service.Handler Nat Nat :=
    LeanIn.Async.Service.Handler.machine fun push acc shellDone =>
      let payload := acc.payload.payload
      let completion : LeanIn.Async.Completion Nat :=
        { done := fun v => do
            shellDone.done v
            if payload == 2 then
              heldRetired.atomically do set true
              parkedLaneResolve heldRetiredPromise
          fail := fun err => shellDone.fail err }
      drainDR7StopHandler.run () push acc.payload.stop heldStarted heldPostSteps payload completion
  let publish : Nat → LeanIn.Task.EAsync IO.Error Unit := fun res =>
    LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO do
      published.atomically do set ((← get) ++ [res])
      if res == 101 then parkedLaneResolve fastPublished
      pure ())
  let onFault : LeanIn.Async.Service.Fault IO.Error → IO Unit := fun f =>
    faults.atomically do set ((← get) ++ [drainFaultTag f])
  let svc ← LeanIn.Async.Service.new handler publish onFault (Runtime.sharedPush e) 4
  let program : LeanIn.Task.EAsync IO.Error String := do
    let acceptReq (n : Nat) : LeanIn.Task.EAsync IO.Error LeanIn.Async.Service.Entry := do
      match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Async.Service.accept svc n) with
      | .accepted entry => pure entry
      | .full => throw (IO.userError s!"DR7 setup: accept {n} was refused as full")
      | .closed => throw (IO.userError s!"DR7 setup: accept {n} was refused as closed")
    let _ ← acceptReq 1
    let _ ← acceptReq 2
    let _ ← Runtime.Leaf.awaitPromiseE hooks fastPublished
    let _ ← Runtime.Leaf.awaitPromiseE hooks heldStarted
    let gate ← monadLift (drainGateNew : IO (Task.Sync.Channel Nat))
    let _ ← Task.MonadAsync.spawn (drainGateMarker gate)
    let closeHandle ← Task.MonadAsync.spawn
      (Task.EAsync.ofAsync
        (LeanIn.Async.Service.drainWith svc
          (.cancelAfter clock (Std.Time.Millisecond.Offset.ofNat 10))))
    drainGateAwait gate
    let pendingBefore ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let advanced ← monadLift (Runtime.HarnessClock.advance hc : IO Bool)
    let now ← monadLift (Runtime.HarnessClock.now hc : IO Nat)
    let report ← Task.MonadAwait.await closeHandle
    let _ ← Runtime.Leaf.awaitPromiseE hooks heldRetiredPromise
    let postSteps ← monadLift (parkedLaneGet heldPostSteps)
    let retired ← monadLift (parkedLaneGet heldRetired)
    let pubs ← monadLift (parkedLaneGet published)
    let faultList ← monadLift (parkedLaneGet faults)
    let out ← monadLift (LeanIn.Async.Service.outstanding svc)
    return (s!"record:draincombinator|case=DR7" ++
      s!"|timerArmed={parkedLaneBoolText (pendingBefore == 1)}" ++
      s!"|advanced={parkedLaneBoolText advanced}" ++
      s!"|clockNow={now}" ++
      s!"|heldPostSteps={postSteps}" ++
      s!"|heldRetired={parkedLaneBoolText retired}" ++
      s!"|published={drainNatLogText pubs}" ++
      s!"|outstanding={out}" ++
      s!"|faults={faultList.length}" ++
      s!"|{drainReportTail report}")
  let result ← try
      Runtime.runVirtual hc e program
    catch err => pure (.error (IO.userError (toString err)))
  match result with
  | .ok line =>
      IO.println line
      return 0
  | .error err =>
      IO.println s!"draincombinator|case=DR7|setupError={parkedLaneField (toString err)}"
      return 2

/-- **DR8 — `Service.drainWith` with an uncancellable publication.** A service handler completes and its
publication starts but is held at a gate; `drainWith (.cancelAfter clock 10)` arms the harness timer and the
clock advances to its deadline. The timeout requests cancellation of the publishing entry once (the report's
`cancelRequested` is 1, while a direct `Entry.cancel` returns `false`), but the entry stays uncancellable and
the close remains unresolved while the publication is held. Releasing the publication gate publishes the
answer once, settles the entry and returns the `.timedOut` report. -/
private def drainDR8 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let hooks ← Runtime.Hooks.new
  let published ← Std.Mutex.new ([] : List Nat)
  let faults ← Std.Mutex.new ([] : List String)
  let handlerCompleted ← Std.Mutex.new false
  let pubStartedRef ← Std.Mutex.new false
  let pubStarted ← parkedLaneNewGate
  let pubGate ← drainNewTask Unit
  let handler : LeanIn.Async.Service.Handler Nat Nat :=
    LeanIn.Async.Service.Handler.machine fun _push _acc shellDone => do
      handlerCompleted.atomically do set true
      shellDone.done 808
  let publish : Nat → LeanIn.Task.EAsync IO.Error Unit := fun res =>
    LeanIn.Task.EAsync.ofAsync do
      LeanIn.Task.Async.ofIO (do
        parkedLaneSet pubStartedRef true
        parkedLaneResolve pubStarted)
      let _ ← LeanIn.Task.Async.await pubGate
      LeanIn.Task.Async.ofIO (do
        published.atomically do set ((← get) ++ [res]))
  let onFault : LeanIn.Async.Service.Fault IO.Error → IO Unit := fun f =>
    faults.atomically do set ((← get) ++ [drainFaultTag f])
  let svc ← LeanIn.Async.Service.new handler publish onFault (Runtime.sharedPush e) 4
  let program : LeanIn.Task.EAsync IO.Error String := do
    let entry ← match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Async.Service.accept svc 8) with
      | .accepted entry => pure entry
      | .full => throw (IO.userError "DR8 setup: the accept was refused as full")
      | .closed => throw (IO.userError "DR8 setup: the accept was refused as closed")
    let _ ← Runtime.Leaf.awaitPromiseE hooks pubStarted
    let handlerDone ← monadLift (parkedLaneGet handlerCompleted)
    let started ← monadLift (parkedLaneGet pubStartedRef)
    let gate ← monadLift (drainGateNew : IO (Task.Sync.Channel Nat))
    let _ ← Task.MonadAsync.spawn (drainGateMarker gate)
    let closeHandle ← Task.MonadAsync.spawn
      (Task.EAsync.ofAsync
        (LeanIn.Async.Service.drainWith svc
          (.cancelAfter clock (Std.Time.Millisecond.Offset.ofNat 10))))
    drainGateAwait gate
    let pendingBefore ← monadLift (Runtime.HarnessClock.pending hc : IO Nat)
    let advanced ← monadLift (Runtime.HarnessClock.advance hc : IO Bool)
    let now ← monadLift (Runtime.HarnessClock.now hc : IO Nat)
    let closePending ← monadLift (show IO Bool from do
      return (← Task.Join.value? closeHandle.cell).isNone)
    let entryCancel ← monadLift (LeanIn.Async.Service.Entry.cancel svc entry)
    let publishedBefore ← monadLift (parkedLaneGet published)
    monadLift (Task.Join.resolve pubGate.cell (Runtime.sharedPush e) () : IO Unit)
    let report ← Task.MonadAwait.await closeHandle
    let pubs ← monadLift (parkedLaneGet published)
    let out ← monadLift (LeanIn.Async.Service.outstanding svc)
    let faultList ← monadLift (parkedLaneGet faults)
    return (s!"record:draincombinator|case=DR8" ++
      s!"|timerArmed={parkedLaneBoolText (pendingBefore == 1)}" ++
      s!"|advanced={parkedLaneBoolText advanced}" ++
      s!"|clockNow={now}" ++
      s!"|handlerCompleted={parkedLaneBoolText handlerDone}" ++
      s!"|pubStarted={parkedLaneBoolText started}" ++
      s!"|closeBeforeRelease={parkedLaneBoolText closePending}" ++
      s!"|entryCancelResult={parkedLaneBoolText entryCancel}" ++
      s!"|publishedBeforeRelease={drainNatLogText publishedBefore}" ++
      s!"|published={drainNatLogText pubs}" ++
      s!"|outstanding={out}" ++
      s!"|faults={faultList.length}" ++
      s!"|{drainReportTail report}")
  let result ← try
      Runtime.runVirtual hc e program
    catch err => pure (.error (IO.userError (toString err)))
  match result with
  | .ok line =>
      IO.println line
      return 0
  | .error err =>
      IO.println s!"draincombinator|case=DR8|setupError={parkedLaneField (toString err)}"
      return 2

/-! ## Group drain contract (`--drain-contract DC1|DC2|DC3|DC4`)

Public-boundary observations of the report-returning group routes. DC1/DC2 run the finite shape (`p=2`,
`count? = some 2`, `forceHandoff = true`) through the pinned and shared report routes with four loopback
clients: two handlers enter and park, their cleanup finalizers block on a cleanup gate after the handlers return,
clients 3 and 4 are attempted while the quota is saturated, and the route task's completion cell is read
non-blockingly while cleanup is blocked. DC3/DC4 run the unbounded shape (`count? = none`) with three clients: A
parks, B fails with `.userError "drain-fail"`, C is attempted after B's close, and the route waits for A. Each
invocation prints one `record:draincontract|case=<DCn>|...` line with fixed field order; only public APIs and
deterministic in-process loopback/promise gates are used. -/

private structure DcpCounts where
  entries : Nat := 0
  terminals : Nat := 0
  cleanupEntries : Nat := 0
  cleanupCompletions : Nat := 0
  nextRole : Nat := 0
  aEntries : Nat := 0
  aTerminals : Nat := 0
  aCleanupEntries : Nat := 0
  aCleanupCompletions : Nat := 0
  bEntries : Nat := 0
  unexpectedEntries : Nat := 0

private def dcpRecordEntry (m : Std.Mutex DcpCounts) : IO Bool :=
  m.atomically do
    let c ← get
    let n := c.entries + 1
    set { c with entries := n }
    return n == 2

private def dcpRecordTerminal (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with terminals := c.terminals + 1 }

private def dcpRecordCleanupEntry (m : Std.Mutex DcpCounts) : IO Bool :=
  m.atomically do
    let c ← get
    let n := c.cleanupEntries + 1
    set { c with cleanupEntries := n }
    return n == 2

private def dcpRecordCleanupCompletion (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with cleanupCompletions := c.cleanupCompletions + 1 }

private def dcpAssignRole (m : Std.Mutex DcpCounts) : IO Nat :=
  m.atomically do
    let c ← get
    let role := c.nextRole
    set { c with nextRole := role + 1 }
    return role

private def dcpRecordAEntry (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with aEntries := c.aEntries + 1 }

private def dcpRecordATerminal (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with aTerminals := c.aTerminals + 1 }

private def dcpRecordACleanupEntry (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with aCleanupEntries := c.aCleanupEntries + 1 }

private def dcpRecordACleanupCompletion (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with aCleanupCompletions := c.aCleanupCompletions + 1 }

private def dcpRecordBEntry (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with bEntries := c.bEntries + 1 }

private def dcpRecordUnexpected (m : Std.Mutex DcpCounts) : IO Unit :=
  m.atomically do
    let c ← get
    set { c with unexpectedEntries := c.unexpectedEntries + 1 }

private def dcpSignal (p : IO.Promise (Except IO.Error Unit)) : IO Unit := do
  IO.Promise.resolve (.ok () : Except IO.Error Unit) p

private def dcpAwaitSignal (p : IO.Promise (Except IO.Error Unit)) : IO Unit := do
  match ← IO.wait p.result? with
  | some (.ok ()) => pure ()
  | some (.error err) => throw err
  | none => throw (IO.userError "drain-contract: signal promise was dropped")

private def dcpPinnedAwaitGate (hooks : Runtime.Hooks) (p : IO.Promise (Except IO.Error Unit)) :
    Runtime.Pinned Unit :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync (Runtime.Leaf.awaitPromiseE hooks p))

private def dcpReplyBytes (req : ByteArray) : ByteArray :=
  ("dc-reply:" ++ String.fromUTF8! req).toUTF8

private structure DcpClientResult where
  outcome : String
  reply : String := ""
  bytes : Nat := 0

private def dcpClientRun (addr : Std.Net.SocketAddress) (request : String) :
    Std.Async.Async DcpClientResult := do
  let c ← Std.Async.TCP.Socket.Client.mk
  let connected ← try
      c.connect addr
      pure true
    catch _ => pure false
  if !connected then
    return { outcome := "connectRefused", reply := "", bytes := 0 }
  try
    c.send request.toUTF8
  catch _ => pure ()
  let mut acc : ByteArray := ByteArray.empty
  let mut more := true
  while more do
    try
      match ← c.recv? 4096 with
      | none => more := false
      | some bs =>
        acc := acc ++ bs
        if acc.size >= 65536 then more := false
    catch _ => more := false
  let outcome := if acc.size == 0 then "closedZero" else "reply"
  return { outcome := outcome, reply := String.fromUTF8! acc, bytes := acc.size }

private def dcpStartClient (addr : Std.Net.SocketAddress) (request : String) :
    IO (_root_.Task (Except IO.Error DcpClientResult)) :=
  IO.asTask (do
    Std.Async.Async.block (dcpClientRun addr request)) _root_.Task.Priority.dedicated

private def dcpAwaitClient (t : _root_.Task (Except IO.Error DcpClientResult)) :
    IO DcpClientResult := do
  match ← IO.wait t with
  | .ok r => pure r
  | .error err => pure { outcome := "ioError", reply := parkedLaneField (toString err), bytes := 0 }

private def dcpPinnedFiniteHandler (hooks : Runtime.Hooks) (countsM : Std.Mutex DcpCounts)
    (entriesReady cleanupEntriesReady handlerGate cleanupGate : IO.Promise (Except IO.Error Unit)) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let body : Runtime.Pinned Unit := do
    let req? ← Runtime.PinnedConn.recv pc 65536
    let req := req?.getD ByteArray.empty
    let reached ← ownerIO pc (dcpRecordEntry countsM)
    if reached then ownerIO pc (dcpSignal entriesReady)
    let _ ← dcpPinnedAwaitGate hooks handlerGate
    Runtime.PinnedConn.send pc (dcpReplyBytes req)
  let fin : Runtime.Pinned Unit := do
    let reached ← ownerIO pc (dcpRecordCleanupEntry countsM)
    if reached then ownerIO pc (dcpSignal cleanupEntriesReady)
    let _ ← dcpPinnedAwaitGate hooks cleanupGate
    ownerIO pc (dcpRecordCleanupCompletion countsM)
  let _ ← Runtime.Pinned.finally body fin
  ownerIO pc (dcpRecordTerminal countsM)

private def dcpSharedFiniteHandler (hooks : Runtime.Hooks) (countsM : Std.Mutex DcpCounts)
    (entriesReady cleanupEntriesReady handlerGate cleanupGate : IO.Promise (Except IO.Error Unit)) :
    Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
  Runtime.Shared.ofEAsync <| do
    let bodyAsync : Task.EAsync IO.Error Unit := do
      let req? ← Runtime.Conn.recv c hooks 65536
      let req := req?.getD ByteArray.empty
      let reached ← monadLift (dcpRecordEntry countsM)
      if reached then monadLift (dcpSignal entriesReady)
      let _ ← Runtime.Leaf.awaitPromiseE hooks handlerGate
      let _ ← Runtime.Conn.send c hooks (dcpReplyBytes req)
      pure ()
    let cleanupAsync : Task.Async Unit := do
      let reached ← monadLift (dcpRecordCleanupEntry countsM)
      if reached then monadLift (dcpSignal cleanupEntriesReady)
      let _ ← Runtime.Leaf.awaitPromise hooks cleanupGate
      monadLift (dcpRecordCleanupCompletion countsM)
    let _ ← Task.Async.«finally» bodyAsync cleanupAsync
    monadLift (dcpRecordTerminal countsM)
    pure ()

private def dcpPinnedUnboundedHandler (hooks : Runtime.Hooks) (countsM : Std.Mutex DcpCounts)
    (aEntered bEntered : IO.Promise (Except IO.Error Unit))
    (aGate : IO.Promise (Except IO.Error Unit)) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let role ← ownerIO pc (dcpAssignRole countsM)
  match role with
  | 0 =>
      let body : Runtime.Pinned Unit := do
        ownerIO pc (dcpRecordAEntry countsM)
        ownerIO pc (dcpSignal aEntered)
        let req? ← Runtime.PinnedConn.recv pc 65536
        let req := req?.getD ByteArray.empty
        let _ ← dcpPinnedAwaitGate hooks aGate
        Runtime.PinnedConn.send pc (dcpReplyBytes req)
      let fin : Runtime.Pinned Unit := do
        ownerIO pc (dcpRecordACleanupEntry countsM)
        ownerIO pc (dcpRecordACleanupCompletion countsM)
      let _ ← Runtime.Pinned.finally body fin
      ownerIO pc (dcpRecordATerminal countsM)
  | 1 =>
      ownerIO pc (dcpRecordBEntry countsM)
      ownerIO pc (dcpSignal bEntered)
      throw (IO.userError "drain-fail")
  | _ =>
      ownerIO pc (dcpRecordUnexpected countsM)
      throw (IO.userError "unexpected connection")

private def dcpSharedUnboundedHandler (hooks : Runtime.Hooks) (countsM : Std.Mutex DcpCounts)
    (aEntered bEntered : IO.Promise (Except IO.Error Unit))
    (aGate : IO.Promise (Except IO.Error Unit)) :
    Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
  Runtime.Shared.ofEAsync <| do
    let role ← monadLift (dcpAssignRole countsM)
    match role with
    | 0 =>
        let bodyAsync : Task.EAsync IO.Error Unit := do
          monadLift (dcpRecordAEntry countsM)
          monadLift (dcpSignal aEntered)
          let req? ← Runtime.Conn.recv c hooks 65536
          let req := req?.getD ByteArray.empty
          let _ ← Runtime.Leaf.awaitPromiseE hooks aGate
          let _ ← Runtime.Conn.send c hooks (dcpReplyBytes req)
          pure ()
        let cleanupAsync : Task.Async Unit := do
          monadLift (dcpRecordACleanupEntry countsM)
          monadLift (dcpRecordACleanupCompletion countsM)
        let _ ← Task.Async.«finally» bodyAsync cleanupAsync
        monadLift (dcpRecordATerminal countsM)
        pure ()
    | 1 =>
        monadLift (dcpRecordBEntry countsM)
        monadLift (dcpSignal bEntered)
        throw (IO.userError "drain-fail")
    | _ =>
        monadLift (dcpRecordUnexpected countsM)
        throw (IO.userError "unexpected connection")

private structure DcpRouteResult where
  carriers : Nat := 0
  outcome : Except IO.Error Unit := .ok ()
  report : Option Runtime.Drain.Report := none
  outer : String := "raised"
  outerText : String := "-"

private def dcpStartRoute {cap : Nat}
    (routeCell : Task.Join Unit)
    (announced : IO.Promise (Except IO.Error Std.Net.SocketAddress))
    (run : (Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit) →
      IO (Runtime.Carriers cap × Except IO.Error Unit × Runtime.Drain.Report)) :
    IO (_root_.Task (Except IO.Error
      (Except String (Nat × Except IO.Error Unit × Runtime.Drain.Report)))) :=
  IO.asTask (do
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      IO.Promise.resolve (.ok addr : Except IO.Error Std.Net.SocketAddress) announced
    let res : Except String (Nat × Except IO.Error Unit × Runtime.Drain.Report) ←
      try
        let (carriers, outcome, report) ← run announce
        pure (.ok (carriers.count, outcome, report))
      catch err =>
        pure (.error (toString err))
    let _ ← Task.Join.resolveFirst routeCell (fun _ => (pure () : BaseIO Unit)) ()
    pure res) _root_.Task.Priority.dedicated

private def dcpAwaitAnnounced (p : IO.Promise (Except IO.Error Std.Net.SocketAddress)) :
    IO Std.Net.SocketAddress := do
  match ← IO.wait p.result? with
  | some (.ok addr) => pure addr
  | some (.error err) => throw err
  | none => throw (IO.userError "drain-contract: announce promise was dropped")

private def dcpRouteResultOf
    (res : Except IO.Error (Except String (Nat × Except IO.Error Unit × Runtime.Drain.Report))) :
    DcpRouteResult :=
  match res with
  | .ok (.ok (n, outcome, report)) =>
      { carriers := n, outcome := outcome, report := some report, outer := "returned", outerText := "-" }
  | .ok (.error msg) =>
      { outer := "raised", outerText := parkedLaneField msg }
  | .error err =>
      { outer := "raised", outerText := parkedLaneField (toString err) }

private def dcpErrorText (e : IO.Error) : String :=
  match e with
  | .userError msg => parkedLaneField msg
  | other => parkedLaneField (toString other)

private def dcpOutcomeKind : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error _ => "error"

private def dcpOutcomeText : Except IO.Error Unit → String
  | .ok () => "-"
  | .error err => dcpErrorText err

private def dcpFallbackReport : Runtime.Drain.Report :=
  { kind := .closed, accepted := 0, settled := 0, cancelRequested := 0, cancelFailures := 0 }

private def dcpRefusedOk (c : DcpClientResult) : Bool :=
  c.bytes == 0 && (c.outcome == "closedZero" || c.outcome == "connectRefused")

private def dcpFiniteRecord (caseId : String) (counts afterRefused whileCleanup : DcpCounts)
    (routePending : Bool) (routeRes : DcpRouteResult)
    (c1 c2 c3 c4 : DcpClientResult) : String :=
  let report := routeRes.report.getD dcpFallbackReport
  let refusedCount := (if dcpRefusedOk c3 then 1 else 0) + (if dcpRefusedOk c4 then 1 else 0)
  let servedCount := (if c1.outcome == "reply" then 1 else 0) + (if c2.outcome == "reply" then 1 else 0)
  ("record:draincontract|case=" ++ caseId ++
   s!"|bodyEntries={counts.entries}|bodyTerminals={counts.terminals}" ++
   s!"|cleanupEntries={counts.cleanupEntries}|cleanupCompletions={counts.cleanupCompletions}" ++
   s!"|entriesAfterRefused={afterRefused.entries}" ++
   s!"|cleanupEntriesWhileBlocked={whileCleanup.cleanupEntries}" ++
   s!"|cleanupCompletionsWhileBlocked={whileCleanup.cleanupCompletions}" ++
   s!"|routePendingBeforeCleanupRelease={parkedLaneBoolText routePending}" ++
   s!"|routeReturned={parkedLaneBoolText (routeRes.outer == "returned")}" ++
   s!"|servedClients={servedCount}" ++
   s!"|client1Outcome={c1.outcome}|client1Bytes={c1.bytes}|client1Reply={parkedLaneField c1.reply}" ++
   s!"|client2Outcome={c2.outcome}|client2Bytes={c2.bytes}|client2Reply={parkedLaneField c2.reply}" ++
   s!"|refusedClients={refusedCount}" ++
   s!"|client3Outcome={c3.outcome}|client3Bytes={c3.bytes}" ++
   s!"|client4Outcome={c4.outcome}|client4Bytes={c4.bytes}" ++
   s!"|carriers={routeRes.carriers}" ++
   s!"|outer={routeRes.outer}|outerText={routeRes.outerText}" ++
   s!"|inner={dcpOutcomeKind routeRes.outcome}|innerText={dcpOutcomeText routeRes.outcome}" ++
   s!"|{drainReportTail report}")

private def dcpUnboundedRecord (caseId : String) (counts : DcpCounts)
    (routePending : Bool) (routeRes : DcpRouteResult)
    (cA cB cC : DcpClientResult) (bClosedBeforeC : Bool) : String :=
  let report := routeRes.report.getD dcpFallbackReport
  let refusedCount := if dcpRefusedOk cC then 1 else 0
  ("record:draincontract|case=" ++ caseId ++
   s!"|aEntries={counts.aEntries}|aTerminals={counts.aTerminals}" ++
   s!"|aCleanupEntries={counts.aCleanupEntries}|aCleanupCompletions={counts.aCleanupCompletions}" ++
   s!"|bEntries={counts.bEntries}|unexpectedEntries={counts.unexpectedEntries}" ++
   s!"|routePendingWhileParked={parkedLaneBoolText routePending}" ++
   s!"|routeReturned={parkedLaneBoolText (routeRes.outer == "returned")}" ++
   s!"|bClosedBeforeC={parkedLaneBoolText bClosedBeforeC}" ++
   s!"|clientAOutcome={cA.outcome}|clientABytes={cA.bytes}|clientAReply={parkedLaneField cA.reply}" ++
   s!"|clientBOutcome={cB.outcome}|clientBBytes={cB.bytes}" ++
   s!"|clientCOutcome={cC.outcome}|clientCBytes={cC.bytes}" ++
   s!"|refusedClients={refusedCount}" ++
   s!"|carriers={routeRes.carriers}" ++
   s!"|outer={routeRes.outer}|outerText={routeRes.outerText}" ++
   s!"|inner={dcpOutcomeKind routeRes.outcome}|innerText={dcpOutcomeText routeRes.outcome}" ++
   s!"|{drainReportTail report}")

private def dcpRunMode (caseId : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch err =>
    IO.println s!"draincontract|case={caseId}|setupError={parkedLaneField (toString err)}"
    return 2

private def drainContractDC1 : IO UInt32 := dcpRunMode "DC1" do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let countsM ← Std.Mutex.new ({} : DcpCounts)
  let handlerGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let entriesReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupEntriesReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let routeCell ← (Task.Join.new : IO (Task.Join Unit))
  let body := dcpPinnedFiniteHandler hooks countsM entriesReady cleanupEntriesReady handlerGate cleanupGate
  let routeTask ← dcpStartRoute routeCell announced
    (fun announce => Runtime.serveGroupCarriersWithReport e hooks 2 (Runtime.loopback 0) (some 2) true announce body)
  let addr ← dcpAwaitAnnounced announced
  let client1 ← dcpStartClient addr "dc1-request-one"
  let client2 ← dcpStartClient addr "dc1-request-two"
  dcpAwaitSignal entriesReady
  let client3 ← dcpStartClient addr "dc1-request-refused-three"
  let client4 ← dcpStartClient addr "dc1-request-refused-four"
  let c3 ← dcpAwaitClient client3
  let c4 ← dcpAwaitClient client4
  let afterRefused ← parkedLaneGet countsM
  dcpSignal handlerGate
  dcpAwaitSignal cleanupEntriesReady
  let routeCellValue ← Task.Join.value? routeCell
  let routePending := routeCellValue.isNone
  let whileCleanup ← parkedLaneGet countsM
  dcpSignal cleanupGate
  let routeRes := dcpRouteResultOf (← IO.wait routeTask)
  let c1 ← dcpAwaitClient client1
  let c2 ← dcpAwaitClient client2
  let counts ← parkedLaneGet countsM
  IO.println (dcpFiniteRecord "DC1" counts afterRefused whileCleanup routePending routeRes c1 c2 c3 c4)
  return 0

private def drainContractDC2 : IO UInt32 := dcpRunMode "DC2" do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let countsM ← Std.Mutex.new ({} : DcpCounts)
  let handlerGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let entriesReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let cleanupEntriesReady ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let routeCell ← (Task.Join.new : IO (Task.Join Unit))
  let body := dcpSharedFiniteHandler hooks countsM entriesReady cleanupEntriesReady handlerGate cleanupGate
  let routeTask ← dcpStartRoute routeCell announced
    (fun announce => Runtime.serveGroupCarriersSharedWithReport e hooks 2 (Runtime.loopback 0) (some 2) true announce body)
  let addr ← dcpAwaitAnnounced announced
  let client1 ← dcpStartClient addr "dc2-request-one"
  let client2 ← dcpStartClient addr "dc2-request-two"
  dcpAwaitSignal entriesReady
  let client3 ← dcpStartClient addr "dc2-request-refused-three"
  let client4 ← dcpStartClient addr "dc2-request-refused-four"
  let c3 ← dcpAwaitClient client3
  let c4 ← dcpAwaitClient client4
  let afterRefused ← parkedLaneGet countsM
  dcpSignal handlerGate
  dcpAwaitSignal cleanupEntriesReady
  let routeCellValue ← Task.Join.value? routeCell
  let routePending := routeCellValue.isNone
  let whileCleanup ← parkedLaneGet countsM
  dcpSignal cleanupGate
  let routeRes := dcpRouteResultOf (← IO.wait routeTask)
  let c1 ← dcpAwaitClient client1
  let c2 ← dcpAwaitClient client2
  let counts ← parkedLaneGet countsM
  IO.println (dcpFiniteRecord "DC2" counts afterRefused whileCleanup routePending routeRes c1 c2 c3 c4)
  return 0

private def drainContractDC3 : IO UInt32 := dcpRunMode "DC3" do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let countsM ← Std.Mutex.new ({} : DcpCounts)
  let aEntered ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let bEntered ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let aGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let routeCell ← (Task.Join.new : IO (Task.Join Unit))
  let body := dcpPinnedUnboundedHandler hooks countsM aEntered bEntered aGate
  let routeTask ← dcpStartRoute routeCell announced
    (fun announce => Runtime.serveGroupCarriersWithReport e hooks 2 (Runtime.loopback 0) none true announce body)
  let addr ← dcpAwaitAnnounced announced
  let clientA ← dcpStartClient addr "dc3-request-a"
  dcpAwaitSignal aEntered
  let clientB ← dcpStartClient addr "dc3-request-b"
  dcpAwaitSignal bEntered
  let cB ← dcpAwaitClient clientB
  let clientC ← dcpStartClient addr "dc3-request-c"
  let cC ← dcpAwaitClient clientC
  let routeCellValue ← Task.Join.value? routeCell
  let routePending := routeCellValue.isNone
  dcpSignal aGate
  let routeRes := dcpRouteResultOf (← IO.wait routeTask)
  let cA ← dcpAwaitClient clientA
  let counts ← parkedLaneGet countsM
  IO.println (dcpUnboundedRecord "DC3" counts routePending routeRes cA cB cC true)
  return 0

private def drainContractDC4 : IO UInt32 := dcpRunMode "DC4" do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← Runtime.Hooks.new
  let countsM ← Std.Mutex.new ({} : DcpCounts)
  let aEntered ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let bEntered ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let aGate ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit)))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let routeCell ← (Task.Join.new : IO (Task.Join Unit))
  let body := dcpSharedUnboundedHandler hooks countsM aEntered bEntered aGate
  let routeTask ← dcpStartRoute routeCell announced
    (fun announce => Runtime.serveGroupCarriersSharedWithReport e hooks 2 (Runtime.loopback 0) none true announce body)
  let addr ← dcpAwaitAnnounced announced
  let clientA ← dcpStartClient addr "dc4-request-a"
  dcpAwaitSignal aEntered
  let clientB ← dcpStartClient addr "dc4-request-b"
  dcpAwaitSignal bEntered
  let cB ← dcpAwaitClient clientB
  let clientC ← dcpStartClient addr "dc4-request-c"
  let cC ← dcpAwaitClient clientC
  let routeCellValue ← Task.Join.value? routeCell
  let routePending := routeCellValue.isNone
  dcpSignal aGate
  let routeRes := dcpRouteResultOf (← IO.wait routeTask)
  let cA ← dcpAwaitClient clientA
  let counts ← parkedLaneGet countsM
  IO.println (dcpUnboundedRecord "DC4" counts routePending routeRes cA cB cC true)
  return 0

/-! ## Native select contract (`--select-contract SL1|SL2|SL3|SL4|SL5`) -/

private def selectContractBool (b : Bool) : String := if b then "yes" else "no"

private def selectContractEsc (s : String) : String :=
  (s.replace "|" "/").replace "\n" " "

private def selectContractOptNat : Option Nat → String
  | some n => s!"some:{n}"
  | none => "none"

private inductive SelectBytesOutcome where
  | read (bytes : ByteArray)
  | wake (n : Nat)
  | idle

private def selectBytesTag : SelectBytesOutcome → String
  | .read _ => "read"
  | .wake _ => "wake"
  | .idle => "idle"

private def selectBytesHex (bytes : ByteArray) : String := Id.run do
  let digits := "0123456789abcdef".toList.toArray
  let mut out := ""
  for b in bytes.toList do
    out := (out.push digits[(b.toNat / 16)]!).push digits[(b.toNat % 16)]!
  return out

private def selectBytesValue : SelectBytesOutcome → String
  | .read b => selectBytesHex b
  | .wake n => toString n
  | .idle => "idle"

private inductive SelectNatOutcome where
  | read (n : Nat)
  | wake (n : Nat)
  | idle
  | cell (n : Nat)

private def selectNatTag : SelectNatOutcome → String
  | .read _ => "read"
  | .wake _ => "wake"
  | .idle => "idle"
  | .cell _ => "cell"

private def selectNatValue : SelectNatOutcome → String
  | .read n => toString n
  | .wake n => toString n
  | .idle => "idle"
  | .cell n => toString n

/-- Await a Join cell through its public value?/onReady operations. -/
private def selectAwaitJoin {α : Type} (cell : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some v => k v ctx
    | none => Task.Join.onReady cell ctx k⟩

/-- **SL1 — three-arm heterogeneous select.** Already-ready later wake arm wins by list order, a
parked select wakes on the wake cell, and a parked select wins on the harness timer arm; each
continuation records the losing waiter counts and timer pending at its entry. -/
private def selectContractSL1 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async String := do
    let readA ← monadLift (Task.Join.new : IO (Task.Join ByteArray))
    let wakeA ← monadLift (Task.Join.resolved (α := Nat) 7)
    let outA ← Runtime.select
      (Runtime.SelectArm.cell readA (fun b => SelectBytesOutcome.read b))
      [ Runtime.SelectArm.cell wakeA (fun n => SelectBytesOutcome.wake n),
        Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectBytesOutcome.idle ]
    let readAWaiters ← monadLift (Task.Join.waiterCount readA)
    let pendingA ← monadLift (Runtime.HarnessClock.pending hc)

    let readB ← monadLift (Task.Join.new : IO (Task.Join ByteArray))
    let wakeB ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let gateB ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let childB ← Task.Async.spawn (show Task.Async (SelectBytesOutcome × Nat × Nat × Nat) from do
      let childPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst gateB childPush ())
      let out ← Runtime.select
        (Runtime.SelectArm.cell readB (fun b => SelectBytesOutcome.read b))
        [ Runtime.SelectArm.cell wakeB (fun n => SelectBytesOutcome.wake n),
          Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectBytesOutcome.idle ]
      let rw ← monadLift (Task.Join.waiterCount readB)
      let ww ← monadLift (Task.Join.waiterCount wakeB)
      let pend ← monadLift (Runtime.HarnessClock.pending hc)
      pure (out, rw, ww, pend))
    let _ ← selectAwaitJoin gateB
    let preBRead ← monadLift (Task.Join.waiterCount readB)
    let preBWake ← monadLift (Task.Join.waiterCount wakeB)
    let preBPend ← monadLift (Runtime.HarnessClock.pending hc)
    let pushB ← Task.Async.push
    monadLift (Task.Join.resolve wakeB pushB 42)
    let (outB, rwB, wwB, pendB) ← Task.Async.await childB

    let readC ← monadLift (Task.Join.new : IO (Task.Join ByteArray))
    let wakeC ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let gateC ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let childC ← Task.Async.spawn (show Task.Async (SelectBytesOutcome × Nat × Nat × Nat) from do
      let childPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst gateC childPush ())
      let out ← Runtime.select
        (Runtime.SelectArm.cell readC (fun b => SelectBytesOutcome.read b))
        [ Runtime.SelectArm.cell wakeC (fun n => SelectBytesOutcome.wake n),
          Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) SelectBytesOutcome.idle ]
      let rw ← monadLift (Task.Join.waiterCount readC)
      let ww ← monadLift (Task.Join.waiterCount wakeC)
      let pend ← monadLift (Runtime.HarnessClock.pending hc)
      pure (out, rw, ww, pend))
    let _ ← selectAwaitJoin gateC
    let preCRead ← monadLift (Task.Join.waiterCount readC)
    let preCWake ← monadLift (Task.Join.waiterCount wakeC)
    let preCPend ← monadLift (Runtime.HarnessClock.pending hc)
    let advC ← monadLift (Runtime.HarnessClock.advance hc)
    let (outC, rwC, wwC, pendC) ← Task.Async.await childC
    let record :=
      s!"record:selectcontract|case=SL1" ++
      s!"|readyTag={selectBytesTag outA}|readyValue={selectBytesValue outA}" ++
      s!"|readyReadWaiters={readAWaiters}|readyPending={pendingA}" ++
      s!"|parkedPreReadWaiters={preBRead}|parkedPreWakeWaiters={preBWake}|parkedPrePending={preBPend}" ++
      s!"|parkedTag={selectBytesTag outB}|parkedValue={selectBytesValue outB}" ++
      s!"|parkedReadWaiters={rwB}|parkedWakeWaiters={wwB}|parkedPending={pendB}" ++
      s!"|timerPreReadWaiters={preCRead}|timerPreWakeWaiters={preCWake}|timerPrePending={preCPend}" ++
      s!"|timerAdvance={selectContractBool advC}" ++
      s!"|timerTag={selectBytesTag outC}|timerValue={selectBytesValue outC}" ++
      s!"|timerReadWaiters={rwC}|timerWakeWaiters={wwC}|timerPending={pendC}"
    return record
  let line? : Except String String ← try
      pure (.ok (← Runtime.runVirtual hc e program))
    catch err => pure (.error (toString err))
  match line? with
  | .ok line => IO.println line; return 0
  | .error err =>
      IO.println s!"record:selectcontract|case=SL1|setupError={selectContractEsc err}"
      return 2

/-- **SL2 — timer-as-effect winner and loser retirement.** A parked timer arm wins on harness
advance; a cell winner retires the timer wheel entry synchronously so `HarnessClock.pending` is
zero at the continuation checkpoint and a later advance finds nothing to fire. -/
private def selectContractSL2 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async String := do
    let cellA ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let gateA ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let childA ← Task.Async.spawn (show Task.Async (SelectNatOutcome × Nat × Nat) from do
      let childPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst gateA childPush ())
      let out ← Runtime.select
        (Runtime.SelectArm.cell cellA SelectNatOutcome.cell)
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) SelectNatOutcome.idle ]
      let cw ← monadLift (Task.Join.waiterCount cellA)
      let pend ← monadLift (Runtime.HarnessClock.pending hc)
      pure (out, cw, pend))
    let _ ← selectAwaitJoin gateA
    let prePendA ← monadLift (Runtime.HarnessClock.pending hc)
    let preCwA ← monadLift (Task.Join.waiterCount cellA)
    let advA ← monadLift (Runtime.HarnessClock.advance hc)
    let (outA, cwA, pendA) ← Task.Async.await childA
    let postPendA ← monadLift (Runtime.HarnessClock.pending hc)

    let cellB ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let gateB ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let idleCont ← Std.Mutex.new (0 : Nat)
    let childB ← Task.Async.spawn (show Task.Async (SelectNatOutcome × Nat × Nat) from do
      let childPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst gateB childPush ())
      let out ← Runtime.select
        (Runtime.SelectArm.cell cellB SelectNatOutcome.cell)
        [ Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) SelectNatOutcome.idle ]
      let cw ← monadLift (Task.Join.waiterCount cellB)
      let pend ← monadLift (Runtime.HarnessClock.pending hc)
      monadLift (match out with
        | .idle => show IO Unit from idleCont.atomically do set ((← get) + 1)
        | _ => pure ())
      pure (out, cw, pend))
    let _ ← selectAwaitJoin gateB
    let prePendB ← monadLift (Runtime.HarnessClock.pending hc)
    let preCwB ← monadLift (Task.Join.waiterCount cellB)
    let pushB ← Task.Async.push
    monadLift (Task.Join.resolve cellB pushB 11)
    let (outB, cwB, pendB) ← Task.Async.await childB
    let lateAdv ← monadLift (Runtime.HarnessClock.advance hc)
    let idleLater ← monadLift (show IO Nat from idleCont.atomically do get)
    let latePend ← monadLift (Runtime.HarnessClock.pending hc)
    let record :=
      s!"record:selectcontract|case=SL2" ++
      s!"|timerPrePending={prePendA}|timerPreCellWaiters={preCwA}" ++
      s!"|timerAdvance={selectContractBool advA}" ++
      s!"|timerTag={selectNatTag outA}|timerValue={selectNatValue outA}" ++
      s!"|timerPostCellWaiters={cwA}|timerPostPending={pendA}|timerPostAdvancePending={postPendA}" ++
      s!"|cellPrePending={prePendB}|cellPreCellWaiters={preCwB}" ++
      s!"|cellTag={selectNatTag outB}|cellValue={selectNatValue outB}" ++
      s!"|cellPostCellWaiters={cwB}|cellPostPending={pendB}" ++
      s!"|cellLateAdvance={selectContractBool lateAdv}" ++
      s!"|cellIdleContinuations={idleLater}|cellLatePending={latePend}"
    return record
  let line? : Except String String ← try
      pure (.ok (← Runtime.runVirtual hc e program))
    catch err => pure (.error (toString err))
  match line? with
  | .ok line => IO.println line; return 0
  | .error err =>
      IO.println s!"record:selectcontract|case=SL2|setupError={selectContractEsc err}"
      return 2

/-- **SL3 — atomic loser retirement and cancellation withdrawal.** A read winner withdraws both
awaiting cell registrations and the timer before its continuation; a cancelled selecting task
withdraws the same registrations and runs no continuation. -/
private def selectContractSL3 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async String := do
    let readA ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let wakeA ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let gateA ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let contA ← Std.Mutex.new (0 : Nat)
    let childA ← Task.Async.spawn
        (show Task.Async (SelectNatOutcome × Nat × Nat × Nat) from do
      let childPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst gateA childPush ())
      let out ← Runtime.select
        (Runtime.SelectArm.cell readA SelectNatOutcome.read)
        [ Runtime.SelectArm.cell wakeA SelectNatOutcome.wake,
          Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectNatOutcome.idle ]
      let rw ← monadLift (Task.Join.waiterCount readA)
      let ww ← monadLift (Task.Join.waiterCount wakeA)
      let pend ← monadLift (Runtime.HarnessClock.pending hc)
      monadLift (show IO Unit from contA.atomically do set ((← get) + 1))
      pure (out, rw, ww, pend))
    let _ ← selectAwaitJoin gateA
    let preARead ← monadLift (Task.Join.waiterCount readA)
    let preAWake ← monadLift (Task.Join.waiterCount wakeA)
    let preAPend ← monadLift (Runtime.HarnessClock.pending hc)
    let push ← Task.Async.push
    monadLift (Task.Join.resolve readA push 17)
    let (outA, rwA, wwA, pendA) ← Task.Async.await childA
    monadLift (Task.Join.resolve wakeA push 23)
    let wakeValue ← monadLift (Task.Join.value? wakeA)
    let flushGate ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let flushChild ← Task.Async.spawn (show Task.Async Unit from do
      let flushPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst flushGate flushPush ())
      pure ())
    let _ ← selectAwaitJoin flushGate
    let _ ← Task.Async.await flushChild
    let contTotal ← monadLift (show IO Nat from contA.atomically do get)

    let readB ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let wakeB ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let gateB ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let contB ← Std.Mutex.new (0 : Nat)
    let childB ← Task.Async.spawn (show Task.Async Unit from do
      let childPush ← Task.Async.push
      monadLift (Task.Join.resolveFirst gateB childPush ())
      let _ ← Runtime.select
        (Runtime.SelectArm.cell readB SelectNatOutcome.read)
        [ Runtime.SelectArm.cell wakeB SelectNatOutcome.wake,
          Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectNatOutcome.idle ]
      monadLift (show IO Unit from contB.atomically do set ((← get) + 1))
      pure ())
    let _ ← selectAwaitJoin gateB
    let preBRead ← monadLift (Task.Join.waiterCount readB)
    let preBWake ← monadLift (Task.Join.waiterCount wakeB)
    let preBPend ← monadLift (Runtime.HarnessClock.pending hc)
    monadLift (Task.Task.cancel childB push ())
    let _ ← Task.Async.await childB
    let postBRead ← monadLift (Task.Join.waiterCount readB)
    let postBWake ← monadLift (Task.Join.waiterCount wakeB)
    let postBPend ← monadLift (Runtime.HarnessClock.pending hc)
    let contBTotal ← monadLift (show IO Nat from contB.atomically do get)
    let record :=
      s!"record:selectcontract|case=SL3" ++
      s!"|readWinPreReadWaiters={preARead}|readWinPreWakeWaiters={preAWake}" ++
      s!"|readWinPrePending={preAPend}" ++
      s!"|readWinTag={selectNatTag outA}|readWinValue={selectNatValue outA}" ++
      s!"|readWinReadWaiters={rwA}|readWinWakeWaiters={wwA}|readWinPending={pendA}" ++
      s!"|readWinContinuations={contTotal}" ++
      s!"|readWinWakeValue={selectContractOptNat wakeValue}" ++
      s!"|cancelPreReadWaiters={preBRead}|cancelPreWakeWaiters={preBWake}" ++
      s!"|cancelPrePending={preBPend}" ++
      s!"|cancelReadWaiters={postBRead}|cancelWakeWaiters={postBWake}" ++
      s!"|cancelPending={postBPend}|cancelContinuations={contBTotal}"
    return record
  let line? : Except String String ← try
      pure (.ok (← Runtime.runVirtual hc e program))
    catch err => pure (.error (toString err))
  match line? with
  | .ok line => IO.println line; return 0
  | .error err =>
      IO.println s!"record:selectcontract|case=SL3|setupError={selectContractEsc err}"
      return 2

/-- **SL4 — homogeneous select-cancels-nothing and producer non-cancellation.** `Task.select`
returns the resolved second handle and leaves the first awaitable with its later value; the new
select withdraws its read registration on wake win and leaves the read cell's value available. -/
private def selectContractSL4 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let program : Task.Async String := do
    let cell1 ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let cell2 ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let tok1 ← monadLift (Task.Cancel.new : IO Task.Cancel)
    let tok2 ← monadLift (Task.Cancel.new : IO Task.Cancel)
    let h1 : Task.Task Nat := ⟨cell1, tok1⟩
    let h2 : Task.Task Nat := ⟨cell2, tok2⟩
    let push ← Task.Async.push
    monadLift (Task.Join.resolve cell2 push 20)
    let winner ← Task.select h1 [h2]
    let homIndex := winner.1
    let homValue := winner.2
    monadLift (Task.Join.resolve cell1 push 10)
    let homLoserValue ← Task.Async.await h1

    let readB ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let wakeB ← monadLift (Task.Join.resolved (α := Nat) 7)
    let outB ← Runtime.select
      (Runtime.SelectArm.cell readB SelectNatOutcome.read)
      [ Runtime.SelectArm.cell wakeB SelectNatOutcome.wake ]
    let readBWaiters ← monadLift (Task.Join.waiterCount readB)
    monadLift (Task.Join.resolve readB push 17)
    let readBValue ← monadLift (Task.Join.value? readB)
    let tokB ← monadLift (Task.Cancel.new : IO Task.Cancel)
    let hB : Task.Task Nat := ⟨readB, tokB⟩
    let newReadAwait ← Task.Async.await hB
    let record :=
      s!"record:selectcontract|case=SL4" ++
      s!"|homIndex={homIndex}|homValue={homValue}|homLoserValue={homLoserValue}" ++
      s!"|newTag={selectNatTag outB}|newValue={selectNatValue outB}" ++
      s!"|newReadWaiters={readBWaiters}" ++
      s!"|newReadValue={selectContractOptNat readBValue}|newReadAwait={newReadAwait}"
    return record
  let line? : Except String String ← try
      pure (.ok (← Runtime.runVirtual hc e program))
    catch err => pure (.error (toString err))
  match line? with
  | .ok line => IO.println line; return 0
  | .error err =>
      IO.println s!"record:selectcontract|case=SL4|setupError={selectContractEsc err}"
      return 2

private structure SelectCtrlObs where
  found : Bool := false
  rounds : Nat := 0
  prePending : Nat := 0
  preRead : Nat := 0
  preWake : Nat := 0
  advance : Bool := false
  afterPending : Nat := 0

private structure SelectStepCheck where
  outcome : Option SelectNatOutcome := none
  readWaiters : Nat := 0
  wakeWaiters : Nat := 0
  pending : Nat := 0

/-- Bounded parked fence for SL5: poll the public timer pending count and both cell waiter
counts until the three-arm select is parked with its timer armed. The bound turns a stall into a
setup error; no clock is read and no sleep is taken. -/
private def selectPollParked (hc : Runtime.HarnessClock) (readCell wakeCell : Task.Join Nat) :
    IO (Bool × Nat × Nat × Nat × Nat) := do
  let mut rounds := 0
  while rounds < 2000000 do
    let p ← Runtime.HarnessClock.pending hc
    let rw ← Task.Join.waiterCount readCell
    let ww ← Task.Join.waiterCount wakeCell
    if p == 1 && rw == 1 && ww == 1 then
      return (true, rounds + 1, p, rw, ww)
    rounds := rounds + 1
  let p ← Runtime.HarnessClock.pending hc
  let rw ← Task.Join.waiterCount readCell
  let ww ← Task.Join.waiterCount wakeCell
  return (false, rounds, p, rw, ww)

/-- **SL5 — ParkedLane step three-arm select and idle reaping.** An attached step selects over a
read cell, a wake cell and a harness timer; a controller actor on worker 1 observes the parked
fence, advances the clock, and the idle winner's continuation sees both waiters and timer pending
withdrawn before the ticket and lane exit deliver `900`. -/
private def selectContractSL5 : IO UInt32 := do
  let e ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let readCell ← (Task.Join.new : IO (Task.Join Nat))
  let wakeCell ← (Task.Join.new : IO (Task.Join Nat))
  let checkCell ← Std.Mutex.new ({} : SelectStepCheck)
  let ctrlCell ← Std.Mutex.new ({} : SelectCtrlObs)
  let line ← IO.mkRef ""
  let controller : Task.Async Unit := do
    let (found, rounds, preP, preRw, preWw) ← Task.Async.ofIO (selectPollParked hc readCell wakeCell)
    let adv ← Task.Async.ofIO (if found then Runtime.HarnessClock.advance hc else pure false)
    let afterP ← Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    monadLift (show IO Unit from ctrlCell.atomically do
      set ({ found := found, rounds := rounds, prePending := preP, preRead := preRw,
             preWake := preWw, advance := adv, afterPending := afterP } : SelectCtrlObs))
  let program : Task.EAsync IO.Error Unit := do
    let h ← monadLift (Runtime.ParkedLane.Home.new (α := Nat) (β := Nat) 1)
    let step : Task.Task Unit → Nat →
        Task.EAsync IO.Error (Runtime.ParkedLane.Step Nat Nat) :=
      fun _ _ => do
        let out ← Task.EAsync.ofAsync (Runtime.select
          (Runtime.SelectArm.cell readCell SelectNatOutcome.read)
          [ Runtime.SelectArm.cell wakeCell SelectNatOutcome.wake,
            Runtime.SelectArm.timer clock (10 : Std.Time.Millisecond.Offset) SelectNatOutcome.idle ])
        let rw ← monadLift (Task.Join.waiterCount readCell)
        let ww ← monadLift (Task.Join.waiterCount wakeCell)
        let pend ← monadLift (Runtime.HarnessClock.pending hc)
        monadLift (show IO Unit from checkCell.atomically do
          set (({ outcome := some out, readWaiters := rw, wakeWaiters := ww, pending := pend } :
            SelectStepCheck)))
        match out with
        | .idle => return Runtime.ParkedLane.Step.exit 900 900
        | .read n => return Runtime.ParkedLane.Step.continue n
        | .wake n => return Runtime.ParkedLane.Step.continue n
        | .cell n => return Runtime.ParkedLane.Step.continue n
    let lane ← Runtime.ParkedLane.attach h step
    let offered ← Task.EAsync.ofAsync (Runtime.ParkedLane.Home.offer h 1)
    let ticket ← parkedLaneRequireOffered offered "SL5 setup: offer 1"
    let ctrlHandle ← monadLift (parkedLaneStartOn e 1 controller)
    let _ ← Task.EAsync.ofAsync (Task.Async.await ctrlHandle)
    let ctrlNow ← monadLift (show IO SelectCtrlObs from ctrlCell.atomically do get)
    unless ctrlNow.found do
      throw (IO.userError
        s!"SL5 setup: no parked three-arm select within {ctrlNow.rounds} rounds")
    let ticketValue ← Runtime.ParkedLane.Ticket.await ticket
    let exitValue ← Task.EAsync.ofAsync (Runtime.ParkedLane.Lane.awaitExit lane)
    let finalRead ← monadLift (Task.Join.waiterCount readCell)
    let finalWake ← monadLift (Task.Join.waiterCount wakeCell)
    let finalPending ← monadLift (Runtime.HarnessClock.pending hc)
    let check ← monadLift (show IO SelectStepCheck from checkCell.atomically do get)
    let winnerTag := match check.outcome with
      | some o => selectNatTag o
      | none => "missing"
    let winnerValue := match check.outcome with
      | some o => selectNatValue o
      | none => "missing"
    let record :=
      s!"record:selectcontract|case=SL5" ++
      s!"|prePending={ctrlNow.prePending}|preReadWaiters={ctrlNow.preRead}" ++
      s!"|preWakeWaiters={ctrlNow.preWake}" ++
      s!"|fenceFound={selectContractBool ctrlNow.found}|fenceRounds={ctrlNow.rounds}" ++
      s!"|advance={selectContractBool ctrlNow.advance}" ++
      s!"|postAdvancePending={ctrlNow.afterPending}" ++
      s!"|checkpointWinner={winnerTag}|checkpointValue={winnerValue}" ++
      s!"|checkpointReadWaiters={check.readWaiters}|checkpointWakeWaiters={check.wakeWaiters}" ++
      s!"|checkpointPending={check.pending}" ++
      s!"|ticket={ticketValue}|exit={parkedLaneExitText exitValue}" ++
      s!"|finalReadWaiters={finalRead}|finalWakeWaiters={finalWake}|finalPending={finalPending}"
    monadLift (show IO Unit from line.set record)
  let outcome ← try
      match ← Runtime.runFresh e program with
      | .ok () => pure (.ok () : Except String Unit)
      | .error err => pure (.error (toString err))
    catch err => pure (.error (toString err))
  let mut joinErr? : Option String := none
  try
    carriers.stop
    carriers.join
  catch err => joinErr? := some (toString err)
  match joinErr?, outcome with
  | some je, _ =>
      IO.println s!"record:selectcontract|case=SL5|setupError={selectContractEsc je}"
      return 2
  | none, .ok () =>
      IO.println (← line.get)
      return 0
  | none, .error err =>
      IO.println s!"record:selectcontract|case=SL5|setupError={selectContractEsc err}"
      return 2

/-! ## Persistent-read probe (`--persistent-read-probe PR1|PR2`) -/

/-- Live payload count read from the public `Join.value?` observable: 0 when unresolved, 1 when
resolved. -/
private def persistentReadLive {α : Type} (cell : Task.Join α) : IO Nat := do
  match ← Task.Join.value? cell with
  | some _ => pure 1
  | none => pure 0

/-- A select outcome rendered as `tag:value` for the repeated-cycle winner sequence. -/
private def persistentReadWinner : SelectBytesOutcome → String
  | .read b => s!"read:{selectBytesHex b}"
  | .wake n => s!"wake:{n}"
  | .idle => "idle"

/-- **PR1 — pre-resolution quiescent checkpoint.** One persistent read cell stays unresolved while a
child select parks on read, wake and harness timer arms; checkpoint A records one read waiter, zero
live payloads, zero read deliveries and one pending timer (affirmative controls); resolving the wake
cell makes the child's continuation checkpoint record the read waiter retired, the timer retired at
zero pending, and the wake winner; resolving the read cell once makes a final single-arm select
return the exact payload with one read delivery and one live payload. -/
private def persistentReadPR1 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let payload : ByteArray := "pr1-persistent-read-payload".toUTF8
  let wakeNum : Nat := 11
  let program : Task.Async String := do
    let readCell ← monadLift (Task.Join.new : IO (Task.Join ByteArray))
    let wakeCell ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let entered ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let ledger ← monadLift (Std.Mutex.new (0 : Nat))
    let bumpIfRead (out : SelectBytesOutcome) : IO Unit :=
      match out with
      | .read _ => ledger.atomically do set ((← get) + 1)
      | _ => pure ()
    let child ← Task.Async.spawn
      (show Task.Async (SelectBytesOutcome × Nat × Nat × Nat × Nat) from do
        let childPush ← Task.Async.push
        monadLift (Task.Join.resolveFirst entered childPush ())
        let out ← Runtime.select
          (Runtime.SelectArm.cell readCell (fun b => SelectBytesOutcome.read b))
          [ Runtime.SelectArm.cell wakeCell (fun n => SelectBytesOutcome.wake n),
            Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectBytesOutcome.idle ]
        monadLift (bumpIfRead out)
        let rw ← monadLift (Task.Join.waiterCount readCell)
        let lv ← monadLift (persistentReadLive readCell)
        let led ← monadLift (show IO Nat from ledger.atomically do get)
        let pend ← monadLift (Runtime.HarnessClock.pending hc)
        pure (out, rw, lv, led, pend))
    let _ ← selectAwaitJoin entered
    let cpW ← monadLift (Task.Join.waiterCount readCell)
    let cpLv ← monadLift (persistentReadLive readCell)
    let cpLed ← monadLift (show IO Nat from ledger.atomically do get)
    let cpPend ← monadLift (Runtime.HarnessClock.pending hc)
    let wakePush ← Task.Async.push
    monadLift (Task.Join.resolve wakeCell wakePush wakeNum)
    let (outB, rwB, lvB, ledB, pendB) ← Task.Async.await child
    let readPush ← Task.Async.push
    monadLift (Task.Join.resolve readCell readPush payload)
    let finalOut ← Runtime.select
      (Runtime.SelectArm.cell readCell (fun b => SelectBytesOutcome.read b))
      []
    monadLift (bumpIfRead finalOut)
    let finalRw ← monadLift (Task.Join.waiterCount readCell)
    let finalCell ← monadLift (Task.Join.value? readCell)
    let finalLed ← monadLift (show IO Nat from ledger.atomically do get)
    let finalLv ← monadLift (persistentReadLive readCell)
    let finalPayload := match finalOut with
      | .read b => selectBytesHex b
      | _ => "none"
    let finalCellValue := match finalCell with
      | some b => selectBytesHex b
      | none => "none"
    let payloadOk := match finalOut, finalCell with
      | .read b, some b2 => b == payload && b2 == payload
      | _, _ => false
    let record :=
      s!"record:persistentread|case=PR1" ++
      s!"|controlWaiters={cpW}|controlLivePayloads={cpLv}" ++
      s!"|controlReadDeliveries={cpLed}|controlTimerPending={cpPend}" ++
      s!"|postWaiterCount={rwB}|postLivePayloads={lvB}" ++
      s!"|postReadDeliveries={ledB}|postTimerPending={pendB}" ++
      s!"|winnerTag={selectBytesTag outB}|winnerValue={selectBytesValue outB}" ++
      s!"|finalTag={selectBytesTag finalOut}|finalPayload={finalPayload}" ++
      s!"|finalCellValue={finalCellValue}|payloadMatches={selectContractBool payloadOk}" ++
      s!"|finalReadWaiterCount={finalRw}|livePayloadsAfterResolution={finalLv}" ++
      s!"|finalReadDeliveries={finalLed}"
    return record
  let line? : Except String String ← try
      pure (.ok (← Runtime.runVirtual hc e program))
    catch err => pure (.error (toString err))
  match line? with
  | .ok line => IO.println line; return 0
  | .error err =>
      IO.println s!"record:persistentread|case=PR1|setupError={selectContractEsc err}"
      return 2

/-- **PR2 — repeated losing cycles against one persistent read cell.** Cycle 1 starts with a parked
child select and records the pre-resolution affirmative controls (one read waiter, zero live
payloads, one pending timer), then loses to wake value 1001. Cycles 2–64 each select the read arm
against a fresh pre-resolved wake cell and a timer arm so both loser registrations retire before the
continuation; every cycle checkpoint records zero read waiters, zero live payloads and zero pending
timers. The persistent read cell stays unresolved for all 64 cycles and is then resolved once, with
a final select returning the exact payload. -/
private def persistentReadPR2 : IO UInt32 := do
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let payload : ByteArray := "pr2-persistent-read-payload".toUTF8
  let program : Task.Async String := do
    let readCell ← monadLift (Task.Join.new : IO (Task.Join ByteArray))
    let ledger ← monadLift (Std.Mutex.new (0 : Nat))
    let bumpIfRead (out : SelectBytesOutcome) : IO Unit :=
      match out with
      | .read _ => ledger.atomically do set ((← get) + 1)
      | _ => pure ()
    let wake1 ← monadLift (Task.Join.new : IO (Task.Join Nat))
    let entered ← monadLift (Task.Join.new : IO (Task.Join Unit))
    let child1 ← Task.Async.spawn
      (show Task.Async (SelectBytesOutcome × Nat × Nat × Nat × Nat) from do
        let childPush ← Task.Async.push
        monadLift (Task.Join.resolveFirst entered childPush ())
        let out ← Runtime.select
          (Runtime.SelectArm.cell readCell (fun b => SelectBytesOutcome.read b))
          [ Runtime.SelectArm.cell wake1 (fun n => SelectBytesOutcome.wake n),
            Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectBytesOutcome.idle ]
        monadLift (bumpIfRead out)
        let rw ← monadLift (Task.Join.waiterCount readCell)
        let lv ← monadLift (persistentReadLive readCell)
        let led ← monadLift (show IO Nat from ledger.atomically do get)
        let pend ← monadLift (Runtime.HarnessClock.pending hc)
        pure (out, rw, lv, led, pend))
    let _ ← selectAwaitJoin entered
    let cpW ← monadLift (Task.Join.waiterCount readCell)
    let cpLv ← monadLift (persistentReadLive readCell)
    let cpLed ← monadLift (show IO Nat from ledger.atomically do get)
    let cpPend ← monadLift (Runtime.HarnessClock.pending hc)
    let push1 ← Task.Async.push
    monadLift (Task.Join.resolve wake1 push1 1001)
    let (out1, rw1, lv1, led1, pend1) ← Task.Async.await child1
    let seq1 := persistentReadWinner out1
    let rec runCycles (remaining wakeVal : Nat) (seq : String)
        (maxW maxLv maxLed maxPend cnt nonRead : Nat) :
        Task.Async (String × Nat × Nat × Nat × Nat × Nat × Nat) := do
      match remaining with
      | 0 => pure (seq, maxW, maxLv, maxLed, maxPend, cnt, nonRead)
      | n + 1 => do
          let wake ← monadLift (Task.Join.resolved (α := Nat) wakeVal)
          let out ← Runtime.select
            (Runtime.SelectArm.cell readCell (fun b => SelectBytesOutcome.read b))
            [ Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) SelectBytesOutcome.idle,
              Runtime.SelectArm.cell wake (fun n => SelectBytesOutcome.wake n) ]
          monadLift (bumpIfRead out)
          let rw ← monadLift (Task.Join.waiterCount readCell)
          let lv ← monadLift (persistentReadLive readCell)
          let led ← monadLift (show IO Nat from ledger.atomically do get)
          let pend ← monadLift (Runtime.HarnessClock.pending hc)
          runCycles n (wakeVal + 1) (seq ++ "," ++ persistentReadWinner out)
            (max maxW rw) (max maxLv lv) (max maxLed led) (max maxPend pend)
            (cnt + 1) (if selectBytesTag out == "read" then nonRead else nonRead + 1)
    let (seqAll, maxW, maxLv, maxLed, maxPend, cycleCount, nonReadCount) ←
      runCycles 63 1002 seq1 (max cpW rw1) (max cpLv lv1) (max cpLed led1) pend1 1
        (if selectBytesTag out1 == "read" then 0 else 1)
    let retainedAfter ← monadLift (Task.Join.waiterCount readCell)
    let timerPendingAfter ← monadLift (Runtime.HarnessClock.pending hc)
    let readPush ← Task.Async.push
    monadLift (Task.Join.resolve readCell readPush payload)
    let finalOut ← Runtime.select
      (Runtime.SelectArm.cell readCell (fun b => SelectBytesOutcome.read b))
      []
    monadLift (bumpIfRead finalOut)
    let finalRw ← monadLift (Task.Join.waiterCount readCell)
    let finalCell ← monadLift (Task.Join.value? readCell)
    let finalLed ← monadLift (show IO Nat from ledger.atomically do get)
    let finalLv ← monadLift (persistentReadLive readCell)
    let finalPayload := match finalOut with
      | .read b => selectBytesHex b
      | _ => "none"
    let finalCellValue := match finalCell with
      | some b => selectBytesHex b
      | none => "none"
    let payloadOk := match finalOut, finalCell with
      | .read b, some b2 => b == payload && b2 == payload
      | _, _ => false
    let record :=
      s!"record:persistentread|case=PR2" ++
      s!"|controlWaiters={cpW}|controlLivePayloads={cpLv}" ++
      s!"|controlReadDeliveries={cpLed}|controlTimerPending={cpPend}" ++
      s!"|cycle1Winner={persistentReadWinner out1}" ++
      s!"|cycle1PostWaiters={rw1}|cycle1PostLivePayloads={lv1}" ++
      s!"|cycle1PostReadDeliveries={led1}|cycle1PostTimerPending={pend1}" ++
      s!"|cycleCount={cycleCount}|winnerNonReadCount={nonReadCount}" ++
      s!"|winnerSequence={seqAll}" ++
      s!"|maxRetainedWaiters={maxW}|retainedAfterCycles={retainedAfter}" ++
      s!"|maxLivePayloadsBeforeResolution={maxLv}" ++
      s!"|maxReadDeliveriesBeforeResolution={maxLed}" ++
      s!"|timerPendingAfterCycle={timerPendingAfter}" ++
      s!"|maxTimerPendingAfterCycle={maxPend}" ++
      s!"|finalTag={selectBytesTag finalOut}|finalPayload={finalPayload}" ++
      s!"|finalCellValue={finalCellValue}|payloadMatches={selectContractBool payloadOk}" ++
      s!"|finalReadWaiterCount={finalRw}|livePayloadsAfterResolution={finalLv}" ++
      s!"|finalReadDeliveries={finalLed}"
    return record
  let line? : Except String String ← try
      pure (.ok (← Runtime.runVirtual hc e program))
    catch err => pure (.error (toString err))
  match line? with
  | .ok line => IO.println line; return 0
  | .error err =>
      IO.println s!"record:persistentread|case=PR2|setupError={selectContractEsc err}"
      return 2
/-- Escape a refusal-message record field so one observation is one line and one `|`-delimited record. -/
private def refusalField (s : String) : String := parkedLaneField s

private def refusalEventNew : IO (Std.Mutex Bool × Std.Condvar) := do
  return (← Std.Mutex.new false, ← Std.Condvar.new)

private def refusalEventSignal (ev : Std.Mutex Bool × Std.Condvar) : IO Unit := do
  ev.1.atomically do
    set true
    ev.2.notifyAll

private def refusalEventWait (ev : Std.Mutex Bool × Std.Condvar) : IO Unit := do
  ev.1.atomicallyOnce ev.2 (pred := do return (← get)) (k := pure ())

/-- Step a computation with an explicit public context and return its first continuation value when the
computation settles synchronously; `none` means it parked and the case did not reach its preflight refusal. -/
private def refusalStepWithCtx {ε α : Type} (ctx : Task.Ctx) (a : Task.EAsync ε α) :
    IO (Option (Except ε α)) := do
  let cell ← Std.Mutex.new (none : Option (Except ε α))
  a.step (fun r _ => cell.atomically do set (some r)) ctx
  cell.atomically do pure (← get)

/-- Build a public runtime-shaped context for one executor and firing worker, with the supplied settlement
capability and identity lookup. -/
private def refusalCtx (e : Sched.Executor LeanIn.Task.Item 256)
    (ownerStop : Option (Sched.Executor.OwnerStop LeanIn.Task.Item))
    (worker : Nat)
    (ownerIdentities : Nat → Option Sched.Executor.WorkerId) : IO Task.Ctx := do
  let cancel ← Task.Cancel.new
  let shared := LeanIn.Runtime.sharedPush e
  let ownerWake : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => Sched.Executor.tryPushPinnedRaw e n it
  pure (Task.Ctx.at cancel (fun _ it => shared it) shared ownerWake
    (Sched.Executor.ownerToken e) ({} : Task.Local) worker none ownerStop ownerIdentities)

private def refusalConnectKind {α : Type} :
    Option (Except LeanIn.Runtime.Io.ConnectFailure α) → String
  | some (.error .timedOut) => "timedOut"
  | some (.error (.failed _)) => "failed"
  | some (.error (.local _)) => "local"
  | some (.ok _) => "ok"
  | none => "parked"

private def refusalConnectMessage {α : Type} :
    Option (Except LeanIn.Runtime.Io.ConnectFailure α) → String
  | some (.error .timedOut) => "-"
  | some (.error (.failed m)) => m
  | some (.error (.local m)) => m
  | some (.ok _) => "-"
  | none => "-"

private def refusalClientKind {α : Type} :
    Option (Except LeanIn.Net.Error α) → String
  | some (.ok _) => "ok"
  | some (.error err) => parkedLaneNetKind err
  | none => "parked"

private def refusalClientMessage {α : Type} :
    Option (Except LeanIn.Net.Error α) → String
  | some (.error (.io m)) => m
  | _ => "-"

private def refusalClientConnectProgram (addr : Std.Net.SocketAddress) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let pc ← LeanIn.Net.Tcp.PinnedClient.connect addr 1000
  LeanIn.Net.Tcp.PinnedClient.close pc

private def refusalSpawnKind :
    Option (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) → String
  | some (.error (.refused _)) => "refused"
  | some (.error (.spawnFailed _ _)) => "spawnFailed"
  | some (.ok _) => "ok"
  | none => "parked"

private def refusalSpawnMessage :
    Option (Except LeanIn.Net.Process.SpawnError LeanIn.Net.Process.Process) → String
  | some (.error (.refused m)) => m
  | some (.error (.spawnFailed status name)) => s!"{status}:{name}"
  | some (.ok _) => "-"
  | none => "-"

private def refusalIOBody {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def refusalAttemptPlaceOn {α : Type}
    (call : LeanIn.Runtime.Pinned (Except IO.Error α)) :
    LeanIn.Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  LeanIn.Runtime.Pinned.handle
    (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

/-- **RM1 — missing-ownerStop pinned connect refusal.** Steps public `Io.connectPinnedChecked` and
`Io.connectPipePinnedChecked` under a public `Task.Ctx.at` context naming the executor and firing lane but
carrying no `ownerStop`, then runs the same TCP connect under a runtime step inside `withCarrierLoop`/`runOn`
as the owner-capable control. Prints one named-field refusal record. -/
private def refusalRM1 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let ctxNoStop ← refusalCtx e none 0 (LeanIn.Runtime.ownerIdentities e)
  let connectRes ← refusalStepWithCtx ctxNoStop
    (LeanIn.Runtime.Io.connectPinnedChecked (LeanIn.Runtime.loopback 0) 1000)
  let pipeRes ← refusalStepWithCtx ctxNoStop
    (LeanIn.Runtime.Io.connectPipePinnedChecked "a198-refusal-pipe".toUTF8 1000)
  let clientRes ← refusalStepWithCtx ctxNoStop
    (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback 0) 1000)
  let (affirmative, clientAffirmative) ← LeanIn.Runtime.withCarrierLoop fun lp => do
    let listener ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 0)
    let addr ← LeanIn.Runtime.Listener.sockName listener
    let res ← LeanIn.Runtime.runOn lp e
      (LeanIn.Runtime.Io.connectPinnedChecked addr 1000)
    let outcome ← match res with
      | .ok (conn, _, _) => do
          let _ ← try LeanIn.Runtime.Io.close conn catch _ => pure ()
          pure "connected"
      | .error .timedOut => pure "timedOut"
      | .error (.failed m) => pure s!"failed:{m}"
      | .error (.local m) => pure s!"local:{m}"
    let clientRes : Except LeanIn.Net.Error Unit ← LeanIn.Runtime.runOn lp e
      (refusalClientConnectProgram addr)
    let clientOutcome ← match clientRes with
      | .ok () => pure "connected"
      | .error err => pure s!"{parkedLaneNetKind err}:{parkedLaneNetDetail err}"
    let _ ← try LeanIn.Runtime.Listener.close listener catch _ => pure ()
    pure (outcome, clientOutcome)
  IO.println (s!"record:refusal|case=RM1" ++
    s!"|connectKind={refusalConnectKind connectRes}" ++
    s!"|connectMessage={refusalField (refusalConnectMessage connectRes)}" ++
    s!"|pipeKind={refusalConnectKind pipeRes}" ++
    s!"|pipeMessage={refusalField (refusalConnectMessage pipeRes)}" ++
    s!"|clientKind={refusalClientKind clientRes}" ++
    s!"|clientMessage={refusalField (refusalClientMessage clientRes)}" ++
    s!"|affirmativeOutcome={refusalField affirmative}" ++
    s!"|clientAffirmativeOutcome={refusalField clientAffirmative}")
  return 0

/-- **RM5 — pinned spawn, strict placeOn and connectPinned owner-check refusals.** Drives the public
`Process.spawnPinned` preflights under public contexts (missing owner stop, lane mismatch, no identity, and a
lane-registered driver with no carrier loop), the public `Runtime.connectPinned`/`connectPipePinned` owner
checks, and one public group route whose handler takes an accepted strict placement and then a refused strict
placement after `Sched.Executor.stop`. Prints one named-field refusal record. -/
private def refusalRM5 : IO UInt32 := do
  let eSpawn ← Sched.Executor.new LeanIn.Task.Item 256 2
  let spawnCap := Sched.Executor.ownerStop eSpawn (Sched.Executor.workerId eSpawn 0)
  let spawnNoOwnerCtx ← refusalCtx eSpawn none 0 (LeanIn.Runtime.ownerIdentities eSpawn)
  let spawnLaneMismatchCtx ← refusalCtx eSpawn (some spawnCap) 1 (LeanIn.Runtime.ownerIdentities eSpawn)
  let spawnNoIdentityCtx ← refusalCtx eSpawn (some spawnCap) 0 (fun _ => none)
  let spawnNoOwnerRes ← refusalStepWithCtx spawnNoOwnerCtx
    (LeanIn.Net.Process.spawnPinned "true")
  let spawnLaneMismatchRes ← refusalStepWithCtx spawnLaneMismatchCtx
    (LeanIn.Net.Process.spawnPinned "true")
  let spawnNoIdentityRes ← refusalStepWithCtx spawnNoIdentityCtx
    (LeanIn.Net.Process.spawnPinned "true")
  let spawnNoLoopRes ← LeanIn.Runtime.runWith eSpawn (pure 0) (pure false)
    (LeanIn.Net.Process.spawnPinned "true")
  let eConn ← Sched.Executor.new LeanIn.Task.Item 256 1
  let eOther ← Sched.Executor.new LeanIn.Task.Item 256 1
  let connAddr := LeanIn.Runtime.loopback 0
  let connBody : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned (Except IO.Error Unit) :=
    fun _ => pure (.ok ())
  let connNoIdentityCtx ← refusalCtx eConn none 0 (fun _ => none)
  let connWrongExecutorCtx ← refusalCtx eOther none 0 (LeanIn.Runtime.ownerIdentities eOther)
  let connNotRegisteredCtx ← refusalCtx eConn none 0 (LeanIn.Runtime.ownerIdentities eConn)
  let connNoIdentityRes ← refusalStepWithCtx connNoIdentityCtx
    (LeanIn.Runtime.connectPinned eConn connAddr 1000 connBody)
  let connWrongExecutorRes ← refusalStepWithCtx connWrongExecutorCtx
    (LeanIn.Runtime.connectPinned eConn connAddr 1000 connBody)
  let connNotRegisteredRes ← refusalStepWithCtx connNotRegisteredCtx
    (LeanIn.Runtime.connectPinned eConn connAddr 1000 connBody)
  let pipePath := "a198-refusal-pipe".toUTF8
  let pipeNoIdentityRes ← refusalStepWithCtx connNoIdentityCtx
    (LeanIn.Runtime.connectPipePinned eConn pipePath 1000)
  let pipeWrongExecutorRes ← refusalStepWithCtx connWrongExecutorCtx
    (LeanIn.Runtime.connectPipePinned eConn pipePath 1000)
  let pipeNotRegisteredRes ← refusalStepWithCtx connNotRegisteredCtx
    (LeanIn.Runtime.connectPipePinned eConn pipePath 1000)
  let ePlace ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let hooks ← LeanIn.Runtime.Hooks.new
  let acceptedRuns ← Std.Mutex.new (0 : Nat)
  let refusedBodyRuns ← Std.Mutex.new (0 : Nat)
  let acceptedValue ← Std.Mutex.new "-"
  let placeChannel ← Std.Mutex.new "-"
  let placeKind ← Std.Mutex.new "-"
  let placeMessage ← Std.Mutex.new "-"
  let placeResumedOwner ← Std.Mutex.new false
  let heldGate ← refusalEventNew
  let releaseGate ← refusalEventNew
  let handler : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit := fun pc => do
    let ownerTid ← ownerIO pc (show IO Nat from do return (← IO.getTID).toNat)
    let body1 : LeanIn.Task.EAsync IO.Error Nat := refusalIOBody do
      acceptedRuns.atomically do modify (fun n => n + 1)
      pure (7 : Nat)
    let res1 ← refusalAttemptPlaceOn (LeanIn.Runtime.Pinned.placeOn 1 (body := body1))
    ownerIO pc (show IO Unit from do
      match res1 with
      | .ok (.ok v) => acceptedValue.atomically do set (toString v)
      | .ok (.error err) =>
          placeChannel.atomically do set "phase1-exceptValue"
          placeMessage.atomically do set (toString err)
      | .error err =>
          placeChannel.atomically do set "phase1-thrown"
          placeMessage.atomically do set (toString err))
    ownerIO pc (refusalEventSignal heldGate)
    ownerIO pc (refusalEventWait releaseGate)
    let body2 : LeanIn.Task.EAsync IO.Error Nat := refusalIOBody do
      refusedBodyRuns.atomically do modify (fun n => n + 1)
      pure (9 : Nat)
    let res2 ← refusalAttemptPlaceOn
      (LeanIn.Runtime.Pinned.placeOn 1 LeanIn.Runtime.Pinned.PlacementPolicy.strict body2)
    let tidAfter ← ownerIO pc (show IO Nat from do return (← IO.getTID).toNat)
    ownerIO pc (show IO Unit from do
      match res2 with
      | .error err =>
          placeChannel.atomically do set "thrown"
          placeKind.atomically do set (parkedLaneIOErrorKind err)
          placeMessage.atomically do set (match err with | .userError m => m | _ => toString err)
      | .ok (.error err) =>
          placeChannel.atomically do set "exceptValue"
          placeKind.atomically do set (parkedLaneIOErrorKind err)
          placeMessage.atomically do set (match err with | .userError m => m | _ => toString err)
      | .ok (.ok v) =>
          placeChannel.atomically do set "value"
          placeMessage.atomically do set (toString v)
      placeResumedOwner.atomically do set (tidAfter == ownerTid))
  let announced ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Std.Net.SocketAddress)))
  let server ← IO.asTask (do
    let (_, outcome) ← LeanIn.Runtime.serveGroupCarriers ePlace hooks 2 (LeanIn.Runtime.loopback 0)
      (some 1) true
      (fun addr _ => IO.Promise.resolve (.ok addr : Except IO.Error Std.Net.SocketAddress) announced)
      handler
    pure outcome) _root_.Task.Priority.dedicated
  let addr ← match ← IO.wait announced.result? with
    | some (.ok a) => pure a
    | some (.error err) => throw err
    | none => throw (IO.userError "RM5: the group route announced no address")
  let client ← IO.asTask (do
    Std.Async.Async.block do
      let c ← Std.Async.TCP.Socket.Client.mk
      c.connect addr
      c.shutdown) _root_.Task.Priority.dedicated
  refusalEventWait heldGate
  ePlace.stop
  refusalEventSignal releaseGate
  let _ ← IO.wait server
  let _ ← IO.wait client
  let acceptedRunsN ← acceptedRuns.atomically do pure (← get)
  let refusedBodyRunsN ← refusedBodyRuns.atomically do pure (← get)
  let acceptedValueText ← acceptedValue.atomically do pure (← get)
  let placeChannelText ← placeChannel.atomically do pure (← get)
  let placeKindText ← placeKind.atomically do pure (← get)
  let placeMessageText ← placeMessage.atomically do pure (← get)
  let placeResumedOwnerBool ← placeResumedOwner.atomically do pure (← get)
  IO.println (s!"record:refusal|case=RM5" ++
    s!"|spawnNoOwnerKind={refusalSpawnKind spawnNoOwnerRes}" ++
    s!"|spawnNoOwnerMessage={refusalField (refusalSpawnMessage spawnNoOwnerRes)}" ++
    s!"|spawnLaneMismatchKind={refusalSpawnKind spawnLaneMismatchRes}" ++
    s!"|spawnLaneMismatchMessage={refusalField (refusalSpawnMessage spawnLaneMismatchRes)}" ++
    s!"|spawnNoIdentityKind={refusalSpawnKind spawnNoIdentityRes}" ++
    s!"|spawnNoIdentityMessage={refusalField (refusalSpawnMessage spawnNoIdentityRes)}" ++
    s!"|spawnNoLoopKind={refusalSpawnKind (some spawnNoLoopRes)}" ++
    s!"|spawnNoLoopMessage={refusalField (refusalSpawnMessage (some spawnNoLoopRes))}" ++
    s!"|connectNoIdentityKind={refusalConnectKind connNoIdentityRes}" ++
    s!"|connectNoIdentityMessage={refusalField (refusalConnectMessage connNoIdentityRes)}" ++
    s!"|connectWrongExecutorKind={refusalConnectKind connWrongExecutorRes}" ++
    s!"|connectWrongExecutorMessage={refusalField (refusalConnectMessage connWrongExecutorRes)}" ++
    s!"|connectNotRegisteredKind={refusalConnectKind connNotRegisteredRes}" ++
    s!"|connectNotRegisteredMessage={refusalField (refusalConnectMessage connNotRegisteredRes)}" ++
    s!"|connectPipeNoIdentityMessage={refusalField (refusalConnectMessage pipeNoIdentityRes)}" ++
    s!"|connectPipeWrongExecutorMessage={refusalField (refusalConnectMessage pipeWrongExecutorRes)}" ++
    s!"|connectPipeNotRegisteredMessage={refusalField (refusalConnectMessage pipeNotRegisteredRes)}" ++
    s!"|connectIdentityMismatch=not-stageable-via-public-context" ++
    s!"|placeOnWorker=1" ++
    s!"|placeOnAcceptedValue={refusalField acceptedValueText}" ++
    s!"|placeOnAcceptedRuns={acceptedRunsN}" ++
    s!"|placeOnRefusalBodyRuns={refusedBodyRunsN}" ++
    s!"|placeOnChannel={placeChannelText}" ++
    s!"|placeOnKind={placeKindText}" ++
    s!"|placeOnMessage={refusalField placeMessageText}" ++
    s!"|placeOnResumedOnOwner={if placeResumedOwnerBool then "yes" else "no"}")
  return 0

/-- Escape-safe yes/no text for a named-field refusal record. -/
private def refusalYesNo (b : Bool) : String := if b then "yes" else "no"

private def refusalOptU64 : Option UInt64 → String
  | some v => toString v
  | none => "none"

private def refusalErrorText : IO.Error → String
  | .userError m => m
  | other => toString other

private def refusalOutcomeText {α : Type} : Except IO.Error α → String
  | .ok _ => "-"
  | .error e => refusalErrorText e

private def refusalUnitOutcome : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error _ => "refused"

private def refusalPrintLine (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def refusalMainCtx : IO Task.Ctx := do
  let cancel ← Task.Cancel.new
  pure (Task.Ctx.unbound cancel (fun _ => pure ()))

private def refusalOldAffinityVoice : String :=
  "Io: the calling thread owns no carrier loop"

private def refusalOldStoppedLoopVoice : String :=
  "Io: the libuv loop has been stopped"

private def refusalOldNestedWithCarrierLoopVoice : String :=
  "Runtime.withCarrierLoop: the calling thread already owns a carrier loop; nest operations on one loop through runOn"

/-- **RM3 — self-stdio adoption entry refusal (no carrier loop) with affinity control.** Steps public
`Runtime.selfStdout`/`selfStdin`/`selfStderr` on the main thread, which owns no carrier loop, records the refusal
and the `isAffinityNoCarrier` predicate, calls the public affinity verb on the same thread as the unchanged
affinity-voice control, then adopts `Runtime.selfStdout` twice under `withCarrierLoop`/`runOn` and closes the
duplicate cleanly. Prints one named-field refusal record. -/
private def refusalRM3 : IO UInt32 := do
  let ctx ← refusalMainCtx
  let stdoutRes ← refusalStepWithCtx ctx LeanIn.Runtime.selfStdout
  let stdinRes ← refusalStepWithCtx ctx LeanIn.Runtime.selfStdin
  let stderrRes ← refusalStepWithCtx ctx LeanIn.Runtime.selfStderr
  let affinityRes : Except IO.Error Unit ←
    try
      LeanIn.Runtime.Io.setCarrierAffinity [0]
      pure (.ok ())
    catch err => pure (.error err)
  let stdoutKind := match stdoutRes with
    | some (.ok _) => "ok"
    | some (.error err) => parkedLaneIOErrorKind err
    | none => "parked"
  let stdoutMsg := match stdoutRes with
    | some (.error err) => refusalErrorText err
    | _ => "-"
  let stdoutAff := match stdoutRes with
    | some (.error err) => refusalYesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err)
    | _ => "no"
  let stdinKind := match stdinRes with
    | some (.ok _) => "ok"
    | some (.error err) => parkedLaneIOErrorKind err
    | none => "parked"
  let stdinMsg := match stdinRes with
    | some (.error err) => refusalErrorText err
    | _ => "-"
  let stdinAff := match stdinRes with
    | some (.error err) => refusalYesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err)
    | _ => "no"
  let stderrKind := match stderrRes with
    | some (.ok _) => "ok"
    | some (.error err) => parkedLaneIOErrorKind err
    | none => "parked"
  let stderrMsg := match stderrRes with
    | some (.error err) => refusalErrorText err
    | _ => "-"
  let stderrAff := match stderrRes with
    | some (.error err) => refusalYesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err)
    | _ => "no"
  let affinityKind := match affinityRes with
    | .ok () => "ok"
    | .error err => parkedLaneIOErrorKind err
  let affinityMsg := refusalOutcomeText affinityRes
  let affinityIs := match affinityRes with
    | .error err => refusalYesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err)
    | .ok () => "no"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let adoptProg : LeanIn.Task.EAsync IO.Error (Option UInt64 × Option UInt64 × String) := do
    let first ← LeanIn.Runtime.selfStdout
    let firstCtx ← monadLift (LeanIn.Runtime.Conn.nativeContext? first)
    let second ← LeanIn.Runtime.selfStdout
    let secondCtx ← monadLift (LeanIn.Runtime.Conn.nativeContext? second)
    let closeOutcome : String ←
      try
        let _ ← LeanIn.Runtime.Io.closeWait first
        pure "ok"
      catch err => pure s!"failed:{refusalField (refusalErrorText err)}"
    pure (firstCtx, secondCtx, closeOutcome)
  let adoption : Except IO.Error (UInt64 × Option UInt64 × Option UInt64 × String) ←
    try
      LeanIn.Runtime.withCarrierLoop fun lp => do
        let res ← LeanIn.Runtime.runOn lp e adoptProg
        match res with
        | .ok (firstCtx, secondCtx, closeOutcome) =>
            pure (.ok (lp.nativeHandle, firstCtx, secondCtx, closeOutcome))
        | .error err => pure (.error err)
    catch err => pure (.error err)
  let (adoptOutcome, adoptMsg, adoptAff, loopCtx, firstCtx, secondCtx, sameCtx, ctxMatches, closeText) :=
    match adoption with
    | .ok (loopHandle, firstCtx, secondCtx, closeOutcome) =>
        let fc := refusalOptU64 firstCtx
        let sc := refusalOptU64 secondCtx
        let same := firstCtx.isSome && firstCtx == secondCtx
        let matchesLoop := firstCtx == some loopHandle
        ("adopted", "-", "no", toString loopHandle, fc, sc,
         refusalYesNo same, refusalYesNo matchesLoop, closeOutcome)
    | .error err =>
        ("failed", refusalErrorText err,
         refusalYesNo (LeanIn.Runtime.Io.isAffinityNoCarrier err),
         "none", "none", "none", "no", "no", "-")
  let oldAdoptionVoice := refusalOldAffinityVoice
  let newAdoptionVoice := stdoutMsg
  refusalPrintLine (s!"record:refusal|case=RM3" ++
    s!"|stdoutKind={stdoutKind}|stdoutMessage={refusalField stdoutMsg}|stdoutIsAffinityNoCarrier={stdoutAff}" ++
    s!"|stdinKind={stdinKind}|stdinMessage={refusalField stdinMsg}|stdinIsAffinityNoCarrier={stdinAff}" ++
    s!"|stderrKind={stderrKind}|stderrMessage={refusalField stderrMsg}|stderrIsAffinityNoCarrier={stderrAff}" ++
    s!"|affinityKind={affinityKind}|affinityMessage={refusalField affinityMsg}" ++
    s!"|affinityIsAffinityNoCarrier={affinityIs}" ++
    s!"|affinityConstant={refusalField LeanIn.Runtime.Io.affinityNoCarrierMessage}" ++
    s!"|adoptionOutcome={adoptOutcome}|adoptionMessage={refusalField adoptMsg}" ++
    s!"|adoptionIsAffinityNoCarrier={adoptAff}" ++
    s!"|loopContext={loopCtx}|adoptionFirstContext={firstCtx}|adoptionSecondContext={secondCtx}" ++
    s!"|adoptionSameContext={sameCtx}|adoptionContextMatchesLoop={ctxMatches}" ++
    s!"|adoptionCloseOutcome={refusalField closeText}" ++
    s!"|newAdoptionVoice={refusalField newAdoptionVoice}" ++
    s!"|oldAdoptionVoice={refusalField oldAdoptionVoice}" ++
    s!"|oldEqualsAffinity={refusalYesNo (oldAdoptionVoice == LeanIn.Runtime.Io.affinityNoCarrierMessage)}" ++
    s!"|newDiffersFromOld={refusalYesNo (newAdoptionVoice != oldAdoptionVoice)}")
  return 0

private def refusalStdoutWrite (text : String) : LeanIn.Task.EAsync IO.Error Unit := do
  let conn ← LeanIn.Runtime.selfStdout
  let _ ← LeanIn.Net.Pipe.connectedStream.write conn text.toUTF8
  pure ()

/-- **RM4 plain — a post-return write on a plain-run adopted connection.** Runs two sequential plain
`Runtime.run e` calls adopting `Runtime.selfStdout`: the first writes `P1\n`, the second writes `P2\n` and is
refused. Prints one named-field refusal record. -/
private def refusalRM4Plain : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let first : Except IO.Error Unit ←
    try LeanIn.Runtime.run e (refusalStdoutWrite "P1\n")
    catch err => pure (.error err)
  let second : Except IO.Error Unit ←
    try LeanIn.Runtime.run e (refusalStdoutWrite "P2\n")
    catch err => pure (.error err)
  let secondKind := match second with
    | .ok () => "ok"
    | .error err => parkedLaneIOErrorKind err
  let secondMsg := refusalOutcomeText second
  let secondIsStopped := match second with
    | .error err => refusalYesNo (LeanIn.Runtime.Io.isStoppedLoop err)
    | .ok () => "no"
  let oldVoice := refusalOldStoppedLoopVoice
  refusalPrintLine (s!"record:refusal|case=RM4|leg=plain" ++
    s!"|firstOutcome={refusalUnitOutcome first}|firstMessage={refusalField (refusalOutcomeText first)}" ++
    s!"|secondOutcome={refusalUnitOutcome second}|secondMessage={refusalField secondMsg}" ++
    s!"|secondKind={secondKind}|secondIsStoppedLoop={secondIsStopped}" ++
    s!"|newStoppedVoice={refusalField secondMsg}|oldStoppedVoice={refusalField oldVoice}" ++
    s!"|oldVoiceDiffers={refusalYesNo (secondMsg != oldVoice)}")
  return 0

/-- **RM4 carrier — two sequential writes on one carrier loop.** Runs `withCarrierLoop` with two sequential
`runOn lp e` calls adopting `Runtime.selfStdout` and writing `C1\n` then `C2\n`. Prints one named-field refusal
record. -/
private def refusalRM4Carrier : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let result : Except IO.Error (Except IO.Error Unit × Except IO.Error Unit) ←
    try
      LeanIn.Runtime.withCarrierLoop fun lp => do
        let r1 : Except IO.Error Unit ←
          try LeanIn.Runtime.runOn lp e (refusalStdoutWrite "C1\n")
          catch err => pure (.error err)
        let r2 : Except IO.Error Unit ←
          try LeanIn.Runtime.runOn lp e (refusalStdoutWrite "C2\n")
          catch err => pure (.error err)
        pure (.ok (r1, r2))
    catch err => pure (.error err)
  match result with
  | .ok (r1, r2) =>
      refusalPrintLine (s!"record:refusal|case=RM4|leg=carrier" ++
        s!"|firstOutcome={refusalUnitOutcome r1}|firstMessage={refusalField (refusalOutcomeText r1)}" ++
        s!"|secondOutcome={refusalUnitOutcome r2}|secondMessage={refusalField (refusalOutcomeText r2)}")
  | .error err =>
      let msg := refusalField (refusalErrorText err)
      refusalPrintLine (s!"record:refusal|case=RM4|leg=carrier" ++
        s!"|firstOutcome=failed|firstMessage={msg}" ++
        s!"|secondOutcome=failed|secondMessage={msg}")
  return 0

/-- **RM4 nested — a nested `withCarrierLoop` call.** Inside one carrier loop, calls `withCarrierLoop` again and
records the refusal. Prints one named-field refusal record. -/
private def refusalRM4Nested : IO UInt32 := do
  let result : Except IO.Error Unit ←
    try
      LeanIn.Runtime.withCarrierLoop fun _ => do
        let inner : Except IO.Error Unit ←
          try
            LeanIn.Runtime.withCarrierLoop fun _ => pure ()
            pure (.ok ())
          catch err => pure (.error err)
        pure inner
    catch err => pure (.error err)
  let (kind, msg) := match result with
    | .ok () => ("ok", "-")
    | .error err => (parkedLaneIOErrorKind err, refusalErrorText err)
  let oldVoice := refusalOldNestedWithCarrierLoopVoice
  refusalPrintLine (s!"record:refusal|case=RM4|leg=nested|kind={kind}" ++
    s!"|message={refusalField msg}" ++
    s!"|oldNestedVoice={refusalField oldVoice}" ++
    s!"|oldVoiceDiffers={refusalYesNo (msg != oldVoice)}")
  return 0

/-- **RM4 drive — a non-owner drive refusal.** A loop is created unbound, bound and bootstrapped by a worker
thread, and the main thread calls public `CarrierLoop.driveOnce` while that worker waits on a detach gate.
Prints one named-field refusal record with the owner and caller thread ids. -/
private def refusalRM4Drive : IO UInt32 := do
  let lp ← LeanIn.Runtime.Io.CarrierLoop.newUnbound
  let ownerIdP ← (IO.Promise.new : IO (IO.Promise Nat))
  let attached ← refusalEventNew
  let detach ← refusalEventNew
  let worker ← IO.asTask (do
    LeanIn.Runtime.Io.CarrierLoop.bindOwner lp
    LeanIn.Runtime.Io.CarrierLoop.bootstrap lp
    let tid := (← IO.getTID).toNat
    IO.Promise.resolve tid ownerIdP
    refusalEventSignal attached
    refusalEventWait detach
    LeanIn.Runtime.Io.CarrierLoop.shutdownAndFree lp) _root_.Task.Priority.dedicated
  refusalEventWait attached
  let ownerTid ← match ← IO.wait ownerIdP.result? with
    | some tid => pure tid
    | none => throw (IO.userError "RM4 drive: owner thread did not report its thread id")
  let hereTid := (← IO.getTID).toNat
  let driveRes : Except IO.Error Bool ←
    try
      let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp true
      pure (.ok true)
    catch err => pure (.error err)
  refusalEventSignal detach
  let _ ← IO.wait worker
  let (kind, msg) := match driveRes with
    | .ok _ => ("ok", "-")
    | .error err => (parkedLaneIOErrorKind err, refusalErrorText err)
  let oldVoice := s!"Io.CarrierLoop: a loop is driven only by its owning carrier thread ({ownerTid}), not {hereTid}"
  refusalPrintLine (s!"record:refusal|case=RM4|leg=drive|kind={kind}" ++
    s!"|message={refusalField msg}|ownerTid={ownerTid}|hereTid={hereTid}" ++
    s!"|oldOwnerVoice={refusalField oldVoice}" ++
    s!"|oldVoiceDiffers={refusalYesNo (msg != oldVoice)}")
  return 0

/-- **RM2 — stable-voice message table.** Prints one `record:refusal` row per concrete MT01–MT26
instantiation, with the production new message, its recorded old voice, the definition site of the public
constant or builder, and the unchanged marker. -/
private def refusalTable : IO UInt32 := do
  let rows : List (String × String × String × String × String × String) := [
    ("MT01", "Io.connect", LeanIn.Runtime.Io.connectPinnedNoOwnerMessage "Io.connect",
      "Io.connect: a pinned connect requires an owning carrier", "LeanIn/Runtime/Io.lean:5971", "no"),
    ("MT01", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedNoOwnerMessage "Io.connectPipePinned",
      "Io.connectPipePinned: a pinned connect requires an owning carrier", "LeanIn/Runtime/Io.lean:5971", "no"),
    ("MT02", "Io.connect", LeanIn.Runtime.Io.connectPinnedLaneMismatchMessage "Io.connect",
      "Io.connect: the recorded current identity names a different lane than the settlement capability", "LeanIn/Runtime/Io.lean:5975", "no"),
    ("MT02", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedLaneMismatchMessage "Io.connectPipePinned",
      "Io.connectPipePinned: the recorded current identity names a different lane than the settlement capability", "LeanIn/Runtime/Io.lean:5975", "no"),
    ("MT03", "Io.connect", LeanIn.Runtime.Io.connectPinnedNoLaneIdentityMessage "Io.connect",
      "Io.connect: a pinned connect requires a recorded current lane identity", "LeanIn/Runtime/Io.lean:5979", "no"),
    ("MT03", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedNoLaneIdentityMessage "Io.connectPipePinned",
      "Io.connectPipePinned: a pinned connect requires a recorded current lane identity", "LeanIn/Runtime/Io.lean:5979", "no"),
    ("MT04", "Io.connect", LeanIn.Runtime.Io.connectPinnedNoLoopMessage "Io.connect",
      "Io.connect: a pinned connect requires an owning carrier loop", "LeanIn/Runtime/Io.lean:5983", "no"),
    ("MT04", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedNoLoopMessage "Io.connectPipePinned",
      "Io.connectPipePinned: a pinned connect requires an owning carrier loop", "LeanIn/Runtime/Io.lean:5983", "no"),
    ("MT05", "Io.connect", LeanIn.Runtime.Io.connectPinnedNoTokenMessage "Io.connect",
      "Io.connect: the connect-token space is exhausted", "LeanIn/Runtime/Io.lean:5987", "no"),
    ("MT05", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedNoTokenMessage "Io.connectPipePinned",
      "Io.connectPipePinned: the connect-token space is exhausted", "LeanIn/Runtime/Io.lean:5987", "no"),
    ("MT06", "Io.connect", LeanIn.Runtime.Io.connectPinnedNoTicketMessage "Io.connect",
      "Io.connect: the registration-ticket space is exhausted", "LeanIn/Runtime/Io.lean:5991", "no"),
    ("MT06", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedNoTicketMessage "Io.connectPipePinned",
      "Io.connectPipePinned: the registration-ticket space is exhausted", "LeanIn/Runtime/Io.lean:5991", "no"),
    ("MT07a", "Io.connect", LeanIn.Runtime.Io.connectSubmissionRefusedMessage,
      "Io.connect: the loop refused a connect submission", "LeanIn/Runtime/Io.lean:5995", "no"),
    ("MT07b", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPipeSubmissionRefusedMessage,
      "Io.connectPipePinned: the loop refused a path connect submission", "LeanIn/Runtime/Io.lean:5999", "no"),
    ("MT08", "Io.connect", LeanIn.Runtime.Io.connectPinnedMismatchedCompletionMessage "Io.connect",
      "Io.connect: the loop delivered a mismatched completion", "LeanIn/Runtime/Io.lean:6003", "no"),
    ("MT08", "Io.connectPipePinned", LeanIn.Runtime.Io.connectPinnedMismatchedCompletionMessage "Io.connectPipePinned",
      "Io.connectPipePinned: the loop delivered a mismatched completion", "LeanIn/Runtime/Io.lean:6003", "no"),
    ("MT09", "Runtime.connectPinned", LeanIn.Runtime.connectPinnedOwnerNoIdentityMessage "Runtime.connectPinned",
      "Runtime.connectPinned: the calling step carries no current firing identity, so the connect's owner cannot be checked", "LeanIn/Runtime/Net.lean:314", "no"),
    ("MT09", "Runtime.connectPipePinned", LeanIn.Runtime.connectPinnedOwnerNoIdentityMessage "Runtime.connectPipePinned",
      "Runtime.connectPipePinned: the calling step carries no current firing identity, so the connect's owner cannot be checked", "LeanIn/Runtime/Net.lean:314", "no"),
    ("MT10", "Runtime.connectPinned", LeanIn.Runtime.connectPinnedOwnerWrongExecutorMessage "Runtime.connectPinned",
      "Runtime.connectPinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership", "LeanIn/Runtime/Net.lean:318", "no"),
    ("MT10", "Runtime.connectPipePinned", LeanIn.Runtime.connectPinnedOwnerWrongExecutorMessage "Runtime.connectPipePinned",
      "Runtime.connectPipePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership", "LeanIn/Runtime/Net.lean:318", "no"),
    ("MT11", "Runtime.connectPinned", LeanIn.Runtime.connectPinnedOwnerNotRegisteredMessage "Runtime.connectPinned",
      "Runtime.connectPinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified", "LeanIn/Runtime/Net.lean:322", "no"),
    ("MT11", "Runtime.connectPipePinned", LeanIn.Runtime.connectPinnedOwnerNotRegisteredMessage "Runtime.connectPipePinned",
      "Runtime.connectPipePinned: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified", "LeanIn/Runtime/Net.lean:322", "no"),
    ("MT12", "Runtime.connectPinned", LeanIn.Runtime.connectPinnedOwnerIdentityMismatchMessage "Runtime.connectPinned",
      "Runtime.connectPinned: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership", "LeanIn/Runtime/Net.lean:326", "no"),
    ("MT12", "Runtime.connectPipePinned", LeanIn.Runtime.connectPinnedOwnerIdentityMismatchMessage "Runtime.connectPipePinned",
      "Runtime.connectPipePinned: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership", "LeanIn/Runtime/Net.lean:326", "no"),
    ("MT13", "exact", LeanIn.Net.Tcp.PinnedClient.pinnedClientConnectNoOwnerMessage,
      "PinnedClient.connect: the owning step carried no owner-stop capability", "LeanIn/Net/Tcp.lean:2551", "no"),
    ("MT14", "op=PinnedClient.recv", LeanIn.Net.Tcp.PinnedClient.pinnedClientOwnerRefusalMessage "PinnedClient.recv",
      "PinnedClient: operation is not on its owning carrier", "LeanIn/Net/Tcp.lean:2556", "no"),
    ("MT15", "exact", LeanIn.Runtime.Io.spawnPinnedNoOwnerMessage,
      "Process.spawnPinned: a pinned spawn requires an owning carrier", "LeanIn/Runtime/Io.lean:8566", "no"),
    ("MT16", "exact", LeanIn.Runtime.Io.spawnPinnedLaneMismatchMessage,
      "Process.spawnPinned: the recorded current identity names a different lane than the settlement capability", "LeanIn/Runtime/Io.lean:8570", "no"),
    ("MT17", "exact", LeanIn.Runtime.Io.spawnPinnedNoLaneIdentityMessage,
      "Process.spawnPinned: a pinned spawn requires a recorded current lane identity", "LeanIn/Runtime/Io.lean:8574", "no"),
    ("MT18", "exact", LeanIn.Runtime.Io.spawnPinnedNoLoopMessage,
      "Process.spawnPinned: a pinned spawn requires an owning carrier loop", "LeanIn/Runtime/Io.lean:8578", "no"),
    ("MT19", "exact", LeanIn.Runtime.Io.spawnPinnedNoTokenMessage,
      "Process.spawnPinned: the spawn-token space is exhausted", "LeanIn/Runtime/Io.lean:8582", "no"),
    ("MT20", "exact", LeanIn.Runtime.Io.spawnPinnedNoTicketMessage,
      "Process.spawnPinned: the registration-ticket space is exhausted", "LeanIn/Runtime/Io.lean:8586", "no"),
    ("MT21", "exact", LeanIn.Runtime.Io.spawnPinnedMismatchedCompletionMessage,
      "Process.spawnPinned: the loop delivered a mismatched completion", "LeanIn/Runtime/Io.lean:8590", "no"),
    ("MT22", "worker=1", LeanIn.Runtime.placeOnRefusedMessage 1,
      "Pinned.placeOn: worker 1's pinned lane refused the placement because its executor stopped accepting pinned work", "LeanIn/Runtime/Net.lean:302", "no"),
    ("MT23", "exact", LeanIn.Runtime.pinnedFinallyRefusedMessage,
      "Pinned.finally: the connection owner's executor stopped accepting work before the finalizer could start", "LeanIn/Runtime/Net.lean:298", "no"),
    ("MT24", "exact", LeanIn.Runtime.pinnedCancelSharedNoAdmissionMessage,
      "Pinned.cancelShared: the target owner's executor stopped accepting pinned work before the request", "LeanIn/Runtime/Net.lean:306", "no"),
    ("MT25", "exact", LeanIn.Runtime.pinnedCancelSharedNoRouteMessage,
      "Pinned.cancelShared: the target owner's route is no longer available", "LeanIn/Runtime/Net.lean:310", "no"),
    ("MT26", "exact", LeanIn.Runtime.pinnedClosedMessage,
      "Pinned: the connection owner's executor closed before the awaited work settled", "LeanIn/Runtime/Net.lean:294", "no")
  ]
  for entry in rows do
    let (row, inst, newText, oldText, controlSite, unchanged) := entry
    IO.println (s!"record:refusal|row={row}|instance={inst}" ++
      s!"|new={refusalField newText}|old={refusalField oldText}" ++
      s!"|controlSite={controlSite}|unchanged={unchanged}")
  return 0

/-- **Refusal-message observation mode.** `--refusal-message <RM1|RM2|RM3|RM4|RM5|table>` prints the
named-field refusal records for the requested case; `RM4` takes a `plain`, `carrier`, `nested` or `drive` leg,
and `RM2` is an alias for `table`. -/
private def refusalMessageMode (args : List String) : IO UInt32 := do
  match args with
  | "RM1" :: _ => refusalRM1
  | "RM5" :: _ => refusalRM5
  | "RM3" :: _ => refusalRM3
  | "RM4" :: rest =>
      match rest with
      | "plain" :: _ => refusalRM4Plain
      | "carrier" :: _ => refusalRM4Carrier
      | "nested" :: _ => refusalRM4Nested
      | "drive" :: _ => refusalRM4Drive
      | _ =>
          IO.eprintln "controls --refusal-message RM4 takes plain, carrier, nested or drive"
          return 2
  | "RM2" :: _ => refusalTable
  | "table" :: _ => refusalTable
  | _ =>
      IO.eprintln "controls --refusal-message takes RM1, RM2, RM3, RM4, RM5 or table"
      return 2

/-- Entry point for `controls --refusal-message <case|table>`, keeping the standard controls baseline
header before the observation. -/
def refusalMessageRun (args : List String) : IO UInt32 := do
  IO.println "controls for the bridge axioms"
  (← IO.getStdout).flush
  refusalMessageMode args

/-- Run every control that can be run, or one executor scenario when named. -/
def runMode (args : List String) : IO UInt32 := do
  -- The affirmative baseline header, in every mode, before any observation: a check reads it to tell
  -- "the executable ran" from "the executable did not", which is a setup error rather than a verdict.
  IO.println "controls for the bridge axioms"
  match args with
  | "--executor-single" :: _ => return ← executorSingle
  | "--executor-trace" :: _ => return ← executorTrace
  | "--executor-park" :: _ => return ← executorPark 256
  | "--executor-queue" :: _ => return ← executorQueue
  | "--executor-lifo-turns" :: _ => return ← executorLifoTurns
  | "--executor-pinned-take" :: _ => return ← executorPinnedTake
  | "--pinned-readiness-publication" :: _ => return ← pinnedReadinessPublication
  | "--pinned-readiness-absent" :: _ => return ← pinnedReadinessAbsent
  | "--atomic-u64-fetch-add" :: _ => return ← atomicU64FetchAdd
  | "--executor-route" :: rest => return ← executorRoute (argNat rest "--bound" 200000)
  | "--runtime-threads" :: _ => return ← runtimeThreads
  | "--runtime-bench" :: _ => return ← runtimeBench
  | "--runtime-tail" :: _ => return ← runtimeTail
  | "--runtime-shared" :: _ => return ← runtimeShared
  | "--runtime-sleep" :: _ => return ← runtimeSleep
  | "--runtime-ops" :: _ => return ← runtimeOps
  | "--runtime-async" :: _ => return ← runtimeAsync
  | "--runtime-unit" :: _ => return ← runtimeUnit
  | "--runtime-chan" :: _ => return ← runtimeChan
  | "--runtime-net" :: _ => return ← runtimeNet
  | "--carrier-server" :: rest => return ← carrierServer rest
  | "--runtime-machine-time" :: _ => return ← runtimeMachineTime
  | "--runtime-time" :: _ => return ← runtimeTime
  | "--runtime-time-loser" :: _ => return ← runtimeTimeLoser
  | "--deadline-cancel-dc1" :: _ => return ← deadlineCancelDc1
  | "--deadline-cancel-dc2" :: _ => return ← deadlineCancelDc2
  | "--deadline-cancel-dc3" :: _ => return ← deadlineCancelDc3
  | "--deadline-cancel-dc4" :: _ => return ← deadlineCancelDc4
  | "--deadline-cancel-dc5" :: _ => return ← deadlineCancelDc5
  | "--deadline-cancel-dc6" :: _ => return ← deadlineCancelDc6
  | "--runtime-read-deadline" :: rest => return ← runtimeReadDeadline rest
  | "--transport-slot-contract" :: _ => return ← transportSlotContract
  | "--transport-read-size" :: _ => return ← transportReadSizeContract
  | "--service-runtime-contract" :: rest =>
    match rest with
    | "R1" :: _ => return ← serviceChannelContract
    | "R2" :: _ => return ← serviceReaderContract
    | "R3" :: _ => return ← serviceWaitContract
    | _ =>
      IO.eprintln "controls --service-runtime-contract takes R1, R2 or R3"
      return 2
  | "--service-affinity-contract" :: rest =>
    match rest with
    | [] | "SA1" :: _ => return ← ServiceAffinity.serviceAffinityContract
    | _ =>
      IO.eprintln "controls --service-affinity-contract takes SA1"
      return 2
  | "--stop-drain-contract" :: rest =>
    return ← StopDrain.stopDrainContract (rest.head?.getD "")
  | "--carrier-start-hook" :: rest =>
    return ← ServiceAffinity.carrierStartHookContract (rest.head?.getD "")
  | "--carrier-affinity" :: rest =>
    return ← ServiceAffinity.carrierAffinity (rest.head?.getD "")
  | "--runtime-connect" :: _ => return ← runtimeConnect
  | "--per-loop-context" :: _ => return ← perLoopContext
  | "--runtime-drain" :: _ => return ← runtimeDrain
  | "--runtime-cancel" :: _ => return ← runtimeCancel
  | "--cancel-finalizer" :: rest => return ← cancelFinalizer rest
  | "--cancel-handler" :: rest =>
    match rest with
    | [] | "CH1" :: _ => return ← cancelHandlerCH1
    | "CH2" :: _ => return ← cancelHandlerCH2
    | "CH3" :: _ => return ← cancelHandlerCH3
    | _ =>
        IO.eprintln "controls --cancel-handler takes CH1, CH2 or CH3"
        return 2
  | "--cancel-shared" :: rest => return ← cancelSharedControl rest
  | "--cancel-model" :: rest => return ← cancelModel rest
  | "--runtime-resolve-cancel" :: _ => return ← runtimeResolveCancel
  | "--runtime-blocking" :: _ => return ← runtimeBlocking
  | "--runtime-sync" :: _ => return ← runtimeSync
  | "--runtime-service" :: rest =>
    return ← runtimeService (((argValue rest "--bound").bind String.toNat?).getD 2)
  | "--runtime-registry" :: _ => return ← runtimeRegistry
  | "--runtime-carriers" :: rest =>
    return ← runtimeCarriers (argNat rest "--workers" 4) (argNat rest "--bound" 20000)
  | "--runtime-select" :: _ => return ← runtimeSelect
  | "--join-set" :: rest =>
    match rest with
    | [] | "JS1" :: _ => return ← joinSetJ1
    | "JS2" :: _ => return ← joinSetJ2
    | "JS3" :: _ => return ← joinSetJ3
    | "JS4" :: _ => return ← joinSetJ4
    | "JS5" :: _ => return ← joinSetJ5
    | "JS6" :: _ => return ← joinSetJ6
    | _ =>
      IO.eprintln "controls --join-set takes JS1, JS2, JS3, JS4, JS5 or JS6"
      return 2
  | "--registry-cancel" :: rest =>
    match rest with
    | [] | "RC1" :: _ => return ← registryCancelRC1
    | "RC2" :: _ => return ← registryCancelRC2
    | "RC3" :: _ => return ← registryCancelRC3
    | "RC4" :: _ => return ← registryCancelRC4
    | "RC5" :: _ => return ← registryCancelRC5
    | "RC6" :: _ => return ← registryCancelRC6
    | _ =>
      IO.eprintln "controls --registry-cancel takes RC1, RC2, RC3, RC4, RC5 or RC6"
      return 2
  | "--signal" :: rest =>
    match rest with
    | [] | "SG1" :: _ => return ← signalSG1
    | "SG2" :: _ => return ← signalSG2
    | "SG3" :: _ => return ← signalSG3
    | "SG4" :: _ => return ← signalSG4
    | "SG5" :: _ => return ← signalSG5
    | "SG6" :: _ => return ← signalSG6
    | "SG7" :: _ => return ← signalSG7
    | _ =>
      IO.eprintln "controls --signal takes SG1, SG2, SG3, SG4, SG5, SG6 or SG7"
  | "--udp-contract" :: rest =>
    match rest with
    | "UD1" :: _ => return ← udpContractUD1
    | "UD2" :: _ => return ← udpContractUD2
    | "UD3" :: _ => return ← udpContractUD3
    | _ =>
      IO.eprintln "controls --udp-contract takes UD1, UD2 or UD3"
      return 2
  | "--select-contract" :: rest =>
    match rest with
    | [] | "SL1" :: _ => return ← selectContractSL1
    | "SL2" :: _ => return ← selectContractSL2
    | "SL3" :: _ => return ← selectContractSL3
    | "SL4" :: _ => return ← selectContractSL4
    | "SL5" :: _ => return ← selectContractSL5
    | _ =>
        IO.eprintln "controls --select-contract takes SL1, SL2, SL3, SL4 or SL5"
        return 2
  | "--persistent-read-probe" :: rest =>
    match rest with
    | [] | "PR1" :: _ => return ← persistentReadPR1
    | "PR2" :: _ => return ← persistentReadPR2
    | _ =>
        IO.eprintln "controls --persistent-read-probe takes PR1 or PR2"
        return 2
  | "--refusal-message" :: rest =>
    return ← refusalMessageMode rest
  | "--parked-lane" :: rest =>
    match rest with
    | [] | "PK1" :: _ => return ← parkedLanePK1
    | "PK2" :: _ => return ← parkedLanePK2
    | "PK3" :: _ => return ← parkedLanePK3
    | "PK4" :: _ => return ← parkedLanePK4
    | _ =>
        IO.eprintln "controls --parked-lane takes PK1, PK2, PK3 or PK4"
        return 2
  | "--drain-combinator" :: rest =>
    match rest with
    | [] | "DR1" :: _ => return ← drainDR1
    | "DR2" :: _ => return ← drainDR2
    | "DR3" :: _ => return ← drainDR3
    | "DR4" :: _ => return ← drainDR4
    | "DR5" :: _ => return ← drainDR5
    | "DR6" :: _ => return ← drainDR6
    | "DR7" :: _ => return ← drainDR7
    | "DR8" :: _ => return ← drainDR8
    | _ =>
        IO.eprintln "controls --drain-combinator takes DR1, DR2, DR3, DR4, DR5, DR6, DR7 or DR8"
        return 2
  | "--drain-contract" :: rest =>
    match rest with
    | [] | "DC1" :: _ => return ← drainContractDC1
    | "DC2" :: _ => return ← drainContractDC2
    | "DC3" :: _ => return ← drainContractDC3
    | "DC4" :: _ => return ← drainContractDC4
    | _ =>
        IO.eprintln "controls --drain-contract takes DC1, DC2, DC3 or DC4"
        return 2
  | "--runtime-handle" :: rest =>
    let readyFile :=
      match argValue rest "--ready-file" with
      | some p => p
      | none   => (argAfter rest "--ready-file").getD ""
    return ← runtimeHandle readyFile
  | "--executor-replay" :: rest =>
    let seed := ((argValue rest "--seed").bind String.toNat?).getD 0
    let script := (argValue rest "--script").getD "main"
    return ← executorReplay seed script
  | _ => pure ()
  IO.println "  A3 (release without ownership) is not tested — see the header."
  IO.println ""
  controlClock 10000
  controlDedicated
  controlWitness
  controlTryLock
  controlNotifyLost 200
  controlPredicateRecheck 200
  controlVMAbort
  controlTimeoutOverlap
  let _ ← controlMutualExclusion 4 500000
  IO.println ""
  IO.println "  done"
  return 0

/-- **Run the named mode, then stop the I/O loop this process started.**

The stop is the process's own bookkeeping rather than a mode's: a mode that bound a listener leaves a loop thread
parked in the shim's `uv_run`, and the Lean task manager waits for every dedicated task at shutdown, so without
this the process would print its record and then never exit. It is a no-op in a mode that bound no listener. -/
def main (args : List String) : IO UInt32 := do
  if args.contains "--native-owner-safety" then
    return ← nativeOwnerSafety
      (args.dropWhile (fun a => a != "--native-owner-safety") |>.drop 1)
  if args.contains "--raw-registry" then
    LeanIn.Runtime.Io.rawRegistrySelfTest
    IO.println "raw registry: register/take/no-double-take/replace/withdraw, live count 0 -- ok"
    return 0
  let code ← runMode args
  Runtime.Io.stop
  return code

end LeanIn.Test

end
