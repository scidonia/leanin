module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Net

public section
/-!
# Serving on several carriers

The listener is bound inside the program `runCarriersWait` runs, so the bind lands on a carrier and that
carrier's own shim context owns the listener and its accepted connections. `runCarriersWait` starts `p`
executor carriers for workers `0 … p-1`; each carrier adopts, drives and frees its own shim loop context, so a
timer or signal a step arms on that carrier is delivered by that carrier's loop. The program's root goes on the
shared inject and any free carrier takes it.

**Where a connection runs.** Its submissions stay bound to the listener's context, so an operation from a
handler on another worker still reaches the loop that accepted it. On the ordinary exclusive route the body
captures its shared executor route in its first step, and asynchronous completions use that route so the
suspended body resumes on a carrier rather than on the loop's callback thread. The accept chain stays on the
carrier that ran it; the handler is a carrier step, not a loop thread. The pool is widened; a single
connection's protocol state machine is not split across two loops.

The completion wait polls rather than parking on the carriers' condition variable: a push uses `notifyOne`, and
a caller competing for that wake can leave the intended carrier asleep. It polls the carriers as well, so a
carrier that ends before the program finishes ends the wait, and its failure is raised by the join.

**The explicit group route.** `serveGroupCarriers` gives each carrier a listener of its own. Worker `0` performs
one group-compatible bind on its own loop. Where the platform supports TCP SO_REUSEPORT, every other worker
binds the same port independently on its own loop. Where it does not, worker `0` alone owns the listening
socket and dispatches each accepted client to a registered worker loop by duplicating its POSIX descriptor,
which that loop's owner adopts as a connection; the other workers park accepts with no native listener. The
handoff is a POSIX-descriptor route, not a Windows fallback, and Windows is unsupported
(`scidonia/leanin#60`). The bootstrap is queued in each worker's own LIFO slot
before the carriers start, so the owner that binds a loop is fixed by placement, not by a wake the executor
cannot target. A
connection is accepted on, and submits to, the loop that owns its listener; `Conn.acceptedLoopId?` reports that
loop per connection. With a count, one shared counter stops every sibling acceptor, each loop closes its own
listener, and every accepted body is drained before the group returns.

The group route delivers differently from the ordinary one, and the difference is what pins a connection to
its carrier. Its accept loop and each body's first step are enqueued on the accepting worker's owner-only
pinned lane instead of the shared inject or a stealable ring, so the accept chain and the handler's first step
stay on the loop's owner; those pushes are made by that owner, so they take the lane alone and wake nobody. The
connection's route records the accepting worker and both pinned verbs, installed before the body starts, so a
socket completion is enqueued for the accepting carrier and the owning loop is woken to take it: a raw
completion the owning loop drains takes the lane alone, an awaited one picks its verb from the registering
step's recorded worker, and a timeout fired on another thread takes the lane, the readiness bit and the
broadcast. A sibling acceptor's abort of another worker's accept takes that worker lane's foreign verb for the
same reason. The body's completion still takes the ordinary local route so the registry's join can collect it.
-/

namespace LeanIn.Runtime

/-- Spawn a computation on the shared inject, so a carrier other than the spawning one may take it. The
completion also takes the shared route: the awaiter may be on another carrier (or parked on a handle), and a
local completion would strand it there. -/
def spawnShared (e : Executor cap) (a : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resumeShared v))
  e.pushInject (Task.Item.sendable it)
  return ⟨cell, cancel⟩

/-- **Run `a` with the local route replaced for its own first step**, restoring the caller's route for the
continuation. A spawn reads `ctx.resume` to enqueue the child, so the override has to wrap the *spawn
computation*, not the child: wrapping the child would be too late. -/
private def withResume (resume : Task.Item → BaseIO Unit) (a : Task.Async α) : Task.Async α :=
  ⟨fun k ctx => a.step (fun v ctx' => k v { ctx' with resume := ctx.resume }) { ctx with resume := resume }⟩

/-- **Spawn onto worker `worker`'s pinned lane.** The item `Async.spawn` enqueues through the parent's local
route is placed on that worker's owner-only FIFO instead; the child's context is rebuilt at fire time from the
unchanged route table, so its later steps take the ordinary route. The spawn step runs on the owner carrier —
the accept loop it belongs to was delivered on that lane — so this push is the owner's: lane only, no
readiness bit and no wake. -/
private def spawnPinned (e : Executor cap) (worker : Nat) (a : Task.Async α) :
    Task.Async (Task.Task α) :=
  -- The item crosses through the same `Sendable` marker every carrier push uses; the executor's pinned
  -- transaction is reached only with a minted marker, so the call below reads `.val` immediately.
  withResume (fun it => Sched.Executor.pushPinnedOwnerRaw e worker (Task.Item.sendable it).val)
    (Task.Async.spawn a)

/-- **The group accept loop's own continuation on the accepting worker's pinned lane.** `acceptRaw`'s `push`
is the lane, and the loop that resolves the accept runs on this worker's own thread, so the push is owner-made:
lane only, no readiness bit and no wake. A sibling acceptor's abort does not come through this registration; it
resolves the parked accept through the foreign verb (`Listener.abortAcceptForeign`). The last step re-binds the
context to that worker's ordinary route. -/
private def acceptPinned (e : Executor cap) (worker : Nat) (l : Listener) : Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    Io.acceptRaw l
      (fun it => Sched.Executor.pushPinnedOwnerRaw e worker (Task.Item.sendable it).val)
      (fun r => k r (ctx.rebind worker))⟩

/-- The accept loop with shared dispatch: an accepted connection is served through `Conn.serveBody` and
spawned on the shared inject. The loop itself stays on the carrier that ran its first step. -/
partial def serveForeverShared (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← monadLift (spawnShared e (Conn.serveBody body c))
  serveForeverShared hooks e l body

/-- Serve exactly `n` connections with shared dispatch, then await all of them. -/
def serveNJoinShared (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener) (n : Nat)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let c ← Listener.accept l hooks
    let h ← monadLift (spawnShared e (Conn.serveBody body c))
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- **One group listener's loop set, shared by its acceptors.** Membership is added before the startup
barrier releases, so every acceptor sees the same set when it begins; `abortAccepts` then reaches every
member. The listeners themselves stay owned by their carrier loops, so only Lean state is touched here and
each loop closes its own native handle. -/
private structure GroupListeners where
  members : Std.Mutex (List Listener)
  terminalError : Std.Mutex (Option IO.Error)

private def GroupListeners.new : IO GroupListeners :=
  return ⟨← Std.Mutex.new ([] : List Listener), ← Std.Mutex.new (none : Option IO.Error)⟩

private def GroupListeners.add (g : GroupListeners) (l : Listener) : IO Unit :=
  g.members.atomically do modify (l :: ·)

private def GroupListeners.recordTerminalError (g : GroupListeners) (e : IO.Error) : IO Unit :=
  g.terminalError.atomically do
    let current ← get
    if current.isNone then set (some e)

private def GroupListeners.terminalError? (g : GroupListeners) : IO (Option IO.Error) :=
  g.terminalError.atomically do return (← get)

/-- Stop every member's accept side. Each listener's parked accept is delivered through the verb of the
caller's identity: a listener this carrier owns takes its registered owner route, and a sibling's takes that
sibling lane's foreign verb, which sets the readiness bit and broadcasts so the sibling's loop is woken. -/
private def GroupListeners.abortAccepts (g : GroupListeners) (e : Executor cap)
    (callerWorker : Nat) : IO Unit := do
  let ls ← g.members.atomically do pure (← get)
  for l in ls do
    try
      if callerWorker == l.ownerWorker then
        l.abortAccept
      else
        l.abortAcceptForeign (fun it =>
          Sched.Executor.pushPinnedRaw e l.ownerWorker (Task.Item.sendable it).val)
    catch _ =>
      pure ()

/-- Close every registered member's accept side, best effort. Used by a startup rollback: a failed arming must
not leave a sibling listening on a group that will never accept, so each loop's close is queued even though
the sibling also closes its own listener after the terminal result reaches it. -/
private def GroupListeners.closeAll (g : GroupListeners) : IO Unit := do
  let ls ← g.members.atomically do pure (← get)
  for l in ls do
    try
      Listener.close l
    catch _ =>
      pure ()

private structure GroupConfig where
  addr  : Std.Net.SocketAddress
  first : Listener

/-- The one-shot startup hand-off. The first worker binds the group's initial listener and publishes its
address and mode; the others wait for it and then join on their own loops. A second barrier holds every
worker until all join attempts have reported, so a partial startup rolls its earlier binds back instead of
accepting on a group that will never be whole. A third barrier releases acceptors only after the group is
ready — the fallback acceptor armed, or every reuseport bind installed — and carries a single terminal
failure to every worker when readiness cannot be reached. -/
private structure GroupStartState where
  config   : Option (Except IO.Error GroupConfig) := none
  attempts : Nat := 0
  bindError : Option IO.Error := none
  armed    : Option (Except IO.Error Unit) := none

private structure GroupStart where
  state : Std.Mutex GroupStartState
  cv    : Std.Condvar

private def GroupStart.new : IO GroupStart :=
  return ⟨← Std.Mutex.new {}, ← Std.Condvar.new⟩

private def GroupStart.publish (s : GroupStart) (r : Except IO.Error GroupConfig) : IO Unit := do
  s.state.atomically do
    set { (← get) with config := some r }
    s.cv.notifyAll

private def GroupStart.waitConfig (s : GroupStart) : IO (Except IO.Error GroupConfig) :=
  s.state.atomicallyOnce s.cv
    (pred := do return (← get).config.isSome)
    (k := do
      match (← get).config with
      | some r => return r
      | none =>
          throw (IO.userError "Runtime: group startup woke without a configuration"))

private def GroupStart.attempt (s : GroupStart) (err : Option IO.Error) : IO Unit := do
  s.state.atomically do
    let st ← get
    let firstError := match st.bindError with
      | some e => some e
      | none   => err
    set { st with attempts := st.attempts + 1, bindError := firstError }
    s.cv.notifyAll

private def GroupStart.waitBound (s : GroupStart) (p : Nat) : IO (Option IO.Error) :=
  s.state.atomicallyOnce s.cv
    (pred := do
      let st ← get
      return st.attempts >= p || st.armed.isSome)
    (k := do return (← get).bindError)

/-- Publish the group's readiness — or the one failure that ends it — so every acceptor either starts after the
whole group is ready or leaves together on the same result. -/
private def GroupStart.publishArmed (s : GroupStart) (r : Except IO.Error Unit) : IO Unit := do
  s.state.atomically do
    set { (← get) with armed := some r }
    s.cv.notifyAll

private def GroupStart.waitArmed (s : GroupStart) : IO (Except IO.Error Unit) :=
  s.state.atomicallyOnce s.cv
    (pred := do return (← get).armed.isSome)
    (k := do
      match (← get).armed with
      | some r => return r
      | none =>
          throw (IO.userError "Runtime: group startup woke without an arming result"))

/-- Bind this worker's place in the group. Worker `0` performs the explicit group-compatible single bind and
publishes its address; every other worker waits for that and joins on its own carrier loop. The blocking
waits are deliberate: a bootstrap must stay on the carrier whose loop it binds, because `currentCarrierLoop?`
is the thread-local that names that loop. -/
private def groupAcquire (e : Executor cap) (worker p : Nat) (addr : Std.Net.SocketAddress)
    (forceHandoff : Bool) (start : GroupStart) (group : GroupListeners) :
    IO (Except IO.Error (Option (Listener × GroupConfig))) := do
  if worker == 0 then
    let mut bound? : Option Listener := none
    let mut attempted := false
    let mut published := false
    try
      let l ← startGroupListener addr forceHandoff worker
      bound? := some l
      let boundAddr ← Listener.sockName l
      let cfg : GroupConfig := { addr := boundAddr, first := l }
      group.add l
      start.attempt none
      attempted := true
      start.publish (.ok cfg)
      published := true
      match ← start.waitBound p with
      | some joinError =>
          -- A sibling could not join. Close every listener this group registered — the source included —
          -- so no partial group keeps the port, and release the others on the same result.
          group.abortAccepts e worker
          group.closeAll
          start.publishArmed (.error joinError)
          pure (.error joinError)
      | none =>
          -- Every worker has joined or registered by now, so the fallback's dispatch set is complete. Only
          -- the binding worker owns the single listener, and only it arms the accept callback. The other
          -- workers do not accept until this result is published.
          let route ← Listener.routeOf l
          let armed : Except IO.Error Unit ←
            if route == .handoff then
              try
                Io.Listener.armAccept l
                pure (.ok ())
              catch armError => pure (.error armError)
            else pure (.ok ())
          match armed with
          | .ok () =>
              start.publishArmed (.ok ())
              pure (.ok (some (l, cfg)))
          | .error armError =>
              -- Arming failed: stop every sibling acceptor, close every registered listener (the source
              -- included), and publish one terminal result. The workers are joined by the carrier wait.
              group.abortAccepts e worker
              group.closeAll
              start.publishArmed (.error armError)
              pure (.error armError)
    catch bindError =>
      if !attempted then
        attempted := true
        start.attempt (some bindError)
      unless published do
        start.publish (.error bindError)
      start.publishArmed (.error bindError)
      group.abortAccepts e worker
      group.closeAll
      match bound? with
      | some l => (try Listener.close l catch _ => pure ())
      | none => pure ()
      pure (.error bindError)
  else
    match ← start.waitConfig with
    | .error e => pure (.error e)
    | .ok cfg =>
        let mut joined? : Option Listener := none
        try
          let l ← cfg.first.joinGroup worker
          joined? := some l
          group.add l
          start.attempt none
          match ← start.waitBound p with
          | some e =>
              match joined? with
              | some l => (try Listener.close l catch _ => pure ())
              | none => pure ()
              pure (.error e)
          | none =>
              -- The join barrier is not enough: acceptance starts only after the group is armed, so a
              -- failed arming reaches every sibling as the same terminal result.
              match ← start.waitArmed with
              | .error e =>
                  match joined? with
                  | some l => (try Listener.close l catch _ => pure ())
                  | none => pure ()
                  pure (.error e)
              | .ok () => pure (.ok (some (l, cfg)))
        catch e =>
          start.attempt (some e)
          let _ ← start.waitBound p
          match joined? with
          | some l => (try Listener.close l catch _ => pure ())
          | none => pure ()
          pure (.error e)

/-- Accept until the group's shared count reaches zero, or without a bound when `count?` is `none`. A stopped
accept is how this loop learns the group is finished, but only when the stop was deliberate; an operational
accept failure stops the siblings and is rethrown so the group reports it instead of returning a short run as
a clean finish. The bodies it already spawned stay in `reg` and are drained by the caller.

The loop's own continuation is delivered on the accepting worker's pinned lane (`acceptPinned`), so it
cannot be stolen off that carrier, and each body is spawned on the same lane. The spawn's initial item goes to
that worker's lane instead of the ordinary slot/ring the placement rule could move, and only that carrier takes
it, so the body's first step stays pinned. Before that spawn, the connection's route is installed as the same
lane, so later completions — a timeout included — are enqueued for the owner and wake its loop. The body's
completion still takes the ordinary local route, so it may finish on any carrier and the registry's join finds
it. -/
private partial def groupAcceptLoop (e : Executor cap) (worker : Nat) (l : Listener)
    (count? : Option Nat) (remaining : IO.Ref Nat) (group : GroupListeners)
    (body : Conn → Task.EAsync IO.Error Unit) (reg : Task.Registry (Except IO.Error Unit)) :
    Task.EAsync IO.Error Unit := do
  let finished : Bool ← match count? with
    | none => pure false
    | some _ =>
        let n ← monadLift (remaining.get : IO Nat)
        pure (n == 0)
  if finished then
    monadLift (group.abortAccepts e worker)
  else
    let accepted : Except IO.Error Conn ←
      try pure (.ok (← acceptPinned e worker l))
      catch acceptError => pure (.error acceptError)
    match accepted with
    | .error acceptError =>
        -- A stopped accept is terminal for this worker, whether the stop came from finite completion or
        -- another worker's failure. Only the worker that observes an operational error publishes it.
        let stopped ← monadLift (Io.Listener.acceptWasStopped l)
        if stopped then
          monadLift (group.abortAccepts e worker)
          return
        else
          monadLift (group.recordTerminalError acceptError)
          monadLift (group.abortAccepts e worker)
          throw acceptError
    | .ok c =>
        -- The pinned lane is named by this worker's index. The connection must be the one that loop
        -- accepted, so the enqueue and the body's first step cannot silently land on another carrier.
        let owner? ← monadLift (Conn.acceptedLoopId? c)
        let expected? ← monadLift (Listener.acceptedLoopId? l)
        unless owner? == expected? do
          throw (IO.userError
            "Runtime.serveGroupCarriers: the accepted connection belongs to another loop")
        let take : Bool ← match count? with
          | none => pure true
          | some _ => monadLift ((remaining.modifyGet fun n =>
              if n == 0 then (false, n) else (true, n - 1)) : IO Bool)
        if take then
          -- Install the delivery route before the body's first step can start a read, a send or a timer: every
          -- later completion is enqueued on this worker's pinned lane and the owning loop is woken to take it.
          -- The owner verb is the lane alone; the foreign verb adds the readiness bit and the broadcast for a
          -- timer that fires on a non-owner thread. The recorded worker is what `joinPush` compares a step's
          -- context against.
          monadLift (Conn.setDelivery c worker
            (fun it => Sched.Executor.pushPinnedOwnerRaw e worker (Task.Item.sendable it).val)
            (fun it => Sched.Executor.pushPinnedRaw e worker (Task.Item.sendable it).val))
          let h ← Task.EAsync.ofAsync (spawnPinned e worker (Conn.serveBody body c))
          monadLift (Task.Registry.add reg h)
        else
          monadLift (Io.close c)
        let nowDone : Bool ← match count? with
          | none => pure false
          | some _ =>
              let n ← monadLift (remaining.get : IO Nat)
              pure (n == 0)
        if nowDone then monadLift (group.abortAccepts e worker)
        groupAcceptLoop e worker l count? remaining group body reg

/-- Serve one group listener on the carrier that bound it. The listener is closed after its acceptors stop and
its accepted bodies drain, so a per-loop shutdown releases that loop's handle while its siblings keep the port. -/
private def serveGroupListener (e : Executor cap) (worker : Nat) (l : Listener)
    (count? : Option Nat) (remaining : IO.Ref Nat) (group : GroupListeners)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  let failure? ← try
      groupAcceptLoop e worker l count? remaining group body reg
      Task.EAsync.ofAsync (Task.Registry.joinAll reg)
      pure (none : Option IO.Error)
    catch e => pure (some e)
  try
    monadLift (Listener.close l)
  catch _ =>
    pure ()
  match failure? with
  | some e => throw e
  | none   => pure ()

private def groupBootstrap (e : Executor cap) (p worker : Nat)
    (addr : Std.Net.SocketAddress) (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Task.EAsync IO.Error Unit)
    (start : GroupStart) (group : GroupListeners) (remaining : IO.Ref Nat) :
    Task.EAsync IO.Error Unit := do
  match ← monadLift (groupAcquire e worker p addr forceHandoff start group) with
  | .error e => throw e
  | .ok none => throw (IO.userError "Runtime.serveGroupCarriers: startup produced no listener")
  | .ok (some (l, cfg)) =>
      try
        if worker == 0 then
          let route ← monadLift (Listener.routeOf l)
          monadLift (announce cfg.addr route)
        serveGroupListener e worker l count? remaining group body
        pure ()
      catch serveError =>
        monadLift (group.abortAccepts e worker)
        throw serveError

/-- **Run `a` on `p` carriers and wait for it.** The caller does not park on the carriers' condition
variable: it polls the program's completion cell, so a `notifyOne` meant for a worker cannot be taken by the
caller. The poll also watches the carriers themselves (`Carriers.anyFinished`), so a carrier that ends before the
program completes — an exception escaping its shift — ends the wait instead of leaving the caller polling for a
completion that cannot arrive. The carriers are stopped and joined on every exit after they start, and a worker's
own failure is raised by the join rather than reported as a clean run; a carrier that left without a result
surfaces as the existing no-result error. -/
def runCarriersWait (e : Executor cap) (p : Nat) (a : Task.Async α) : IO (Carriers cap × α) := do
  if p == 0 then throw (.userError "Runtime.runCarriersWait: at least one carrier is required")
  let c ← startCarriersFrom e 0 p
  -- Everything after startup — allocating the completion cell, clearing the flag, building and pushing the root's
  -- item, the wait, and reading the result — is under one cleanup: any failure stops the carriers it started and
  -- joins them before it is propagated. `Carriers.join` awaits every thread before raising, so a failure does not
  -- skip the carriers after the one that reported it.
  try
    let done ← Std.Mutex.new (none : Option α)
    e.clearFinished
    let cancel ← Task.Cancel.new
    let finish : α → Task.Ctx → IO Unit := fun v _ => do
      let (_, failure) ← Task.Cancel.settle cancel .completed
      done.atomically do set (some v)
      e.noteFinished
      if let some e := failure then throw e
    let it := Task.Item.ofIndexed (some cancel) (fired cancel e a finish)
    e.pushInject (Task.Item.sendable it)
    -- **Stop waiting when the program finishes, or when a carrier leaves.** Polling only the program's own cell
    -- would wait forever if a carrier raised: the exception ends that thread and nothing then delivers the
    -- completion. The cadence is `Executor.waitFinished`'s — one millisecond between reads, and no wait on `e.cv`,
    -- because a push wakes one waiter and the caller competing for that wake would leave a carrier asleep.
    let mut waiting := true
    while waiting do
      let finished ← done.atomically do return (← get).isSome
      if finished then waiting := false
      else if ← c.anyFinished then waiting := false
      else IO.sleep 1
    -- Read the result after the wait only: a completion recorded while a carrier is leaving is still returned,
    -- and a carrier that left without one surfaces as the existing no-result error.
    match ← done.atomically do return (← get) with
    | some v => return (c, v)
    | none => throw (.userError "runCarriersWait: no result")
  finally
    -- A stop that throws must not skip the join: joining is what awaits every carrier and surfaces a worker's
    -- failure, so it is attempted unconditionally.
    try
      c.stop
    finally
      c.join

/-- **Serve one listener per carrier for the explicit group route.** Worker `0` binds the first listener on
its own loop and publishes the address; every other worker joins on its own loop after that single bind, so
fanout happens here rather than in `Listener.bind`. With `count? = some n` the acceptors share one counter and
the zero hit aborts every sibling's parked accept before each loop closes its own listener and drains its
accepted bodies. `forceHandoff` selects the single-acceptor fallback for a test or for a platform without TCP
SO_REUSEPORT; otherwise the first bind attempts an owned SO_REUSEPORT listener, and when the platform or
kernel refuses reuseport worker `0` owns the only listener and dispatches accepted sockets to the other
workers' loops. That fallback duplicates a POSIX descriptor per accepted socket, so it is not a Windows
route; Windows is unsupported (`scidonia/leanin#60`).

A connection belongs to the loop that accepted it. The accept loop's own continuation and every body's first
step are enqueued on that loop's owner-only pinned lane, named by the bootstrap's explicit worker index, and the
connection's raw-completion route is that same lane, installed before its body starts; so the accept chain, the
first step and every later completion stay on the accepting carrier, and `Conn.deliver` wakes that loop natively
after enqueueing. The bootstrap tasks are placed in each worker's own LIFO slot before the carriers start, so
the owner that binds a loop is fixed by placement rather than by a wake that cannot target it.

The handler is the route's `Task.EAsync IO.Error Unit` body, so a handler failure must travel as that effect's
error. A raw `IO` exception escaping a handler, and calling `serveGroupCarriers` on an executor with
pre-existing carriers, are unsupported until lifecycle hardening under `scidonia/leanin#65`. -/
def serveGroupCarriers (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Task.EAsync IO.Error Unit) : IO (Carriers cap × Except IO.Error Unit) := do
  if p == 0 then throw (.userError "Runtime.serveGroupCarriers: at least one carrier is required")
  if p > e.workerCount then
    throw (.userError s!"Runtime.serveGroupCarriers: {p} carriers exceed the executor's {e.workerCount} workers")
  let start ← GroupStart.new
  let group ← GroupListeners.new
  let remaining ← IO.mkRef (count?.getD 0)
  let doneLeft ← IO.mkRef p
  let result ← (Task.Join.new : IO (Task.Join (Except IO.Error Unit)))
  for worker in List.range p do
    let a : Task.EAsync IO.Error Unit :=
      groupBootstrap e p worker addr count? forceHandoff announce body start group remaining
    let cancel ← Task.Cancel.new
    let done : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
      let last ← doneLeft.modifyGet fun n => if n <= 1 then (true, 0) else (false, n - 1)
      if last then
        let outcome ← match ← group.terminalError? with
          | some e => pure (.error e)
          | none => pure r
        Task.Join.resolveFirst result (sharedPush e) outcome
    e.spawnInto worker (Task.Item.ofIndexed (some cancel) (fired cancel e a done))
  let program : Task.EAsync IO.Error Unit := do
    let cancel ← monadLift Task.Cancel.new
    Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨result, cancel⟩)
  let (c, outcome) ← runCarriersWait e p program
  return (c, outcome)

end LeanIn.Runtime
end
