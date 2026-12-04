module

public import Std
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.Time
public import LeanIn.Task.Error
public import LeanIn.Task.Registry
public import LeanIn.Task.Sync


public section
/-!
# Sockets on our carriers

`interface.md` §4 records which leaf operations are ours. For sockets, `LeanIn/Runtime/Io.lean` owns the shim loops
and operations. In the default context, raw completions are delivered inline on their loop. A listener bound inside
a carrier program is driven by that carrier; on the ordinary exclusive route a carrier-bound `Conn` body captures
shared delivery in its first step, so raw socket completions enqueue their continuation for a carrier. The scoped
exception is a connection accepted through `Runtime.serveGroupCarriers`: the group wrapper installs the accepting
worker's pinned enqueue with `Conn.setDelivery` before the body's first step, so its raw and awaited completions
are enqueued for that carrier and resume on its owner, whichever thread delivered them. The route has two verbs:
the owning carrier's own loop callback takes the lane alone (no readiness bit, no wake), while a delivery from
another thread — a timeout on a timer thread, a sibling acceptor's abort — sets the owner's readiness bit and
wakes its loop. A group listener served
directly through this file's accept loops, or through `Io.accept`, `Io.acceptRaw` or `Io.tryAccept`, gets no such
installation, so those routes are unsupported when the body's continuations must stay on the accepting loop's
owner; an ordinary `.exclusive` listener keeps the shared route. This file keeps the operations' names,
types and meanings; what changed is what they run on.

**One connection name.** `Conn` is the connection: what an accept loop hands to a per-connection body, what
`Http.serveConn` drives, and what `Runtime.Io.connect` returns.

**A connection's lifetime is its body's.** The accept loops run every body through `Conn.serveBody`, which closes the
connection when the body is done with it — on its return and on its failure. The socket has to go either way: the
peer's read ends at the FIN, and the shim's slot comes back, which is what the service's own obligations count an
admitted connection by. The shim holds the handle, so whoever handed the connection over says so.

**The accept loop is still ours, and that is W10's finding, not W9's convenience.** `Std.Http.Server` cannot give
us one: its own loop runs as a stock `Task` (`Server.lean:193`), which is the observation SC19's carrier clause
reports. So the loop lives here, over a listener whose accepts come back as our computations.

**Every operation returns a failure rather than raising it.** This is the first place `EAsync` is the right
answer rather than a convenience: a client that closes a connection mid-request, or a socket that reports
ECONNRESET, is the *normal* case for a server, so the error travels with the value. A panic here would take the
process down for an event a server meets every day.

**What the leaf registry no longer sees.** `Runtime.Hooks` counts registrations on `Std.Async` leaves. A server
operation on this path registers no leaf — it parks on a cell the libuv loop resolves — so `Runtime.pending`
does not count a parked read or write any more. The `hooks` parameter below is carried because the accept loops
and `Http.lean` pass it and their signatures are theirs; no socket operation here reads it.

**The pinned and shared surfaces.** `Pinned α` is a computation that belongs to the carrier that spawned it:
`PinnedConn` gives its operations, `PinnedTask` is its handle, and `Pinned.await` refuses a handle owned by
another carrier. `Shared α`/`SharedTask` are the explicit other side: `Pinned.detach` starts shared work, and
`Pinned.awaitShared` is the one verb that waits for it. The ordinary serving routes below still take
`Conn → Task.EAsync`; a route adopts the surface when it installs the accepting worker's delivery route and
marks the connection pinned before the body's first step. -/

namespace LeanIn.Runtime

/-- Bind and listen. Port `0` asks the OS for an ephemeral one, which `sockName` then reports — binding before
anything is served, so a client that connects immediately meets a listening socket rather than a race.

`backlog` is carried for the callers' signature and does not reach the shim, whose listen backlog is libuv's own
argument.

The address policy is loopback-only by default: `127.0.0.1` binds the IPv4 loopback, `::1` the IPv6 loopback
with IPv6-only set, and `::ffff:127.0.0.1` the v4-mapped loopback whose IPv4 mapping accepts `127.0.0.1` clients
and reports them as mapped IPv6 peers. Any other address is refused loudly rather than bound differently from
what the caller asked for.

`dualStack` is off by default, and enabling it is the only way to bind the IPv6 wildcard `::`: the socket is
then bound dual-stack, so one handle accepts native IPv6 and IPv4 peers. Enabling it for an IPv4 address is
refused rather than silently ignored, because the wildcard bind is the network-exposure boundary and must be
requested explicitly. -/
def Listener.bind (addr : Std.Net.SocketAddress) (backlog : UInt32 := 1024)
    (dualStack : Bool := false) : IO Listener :=
  Io.startListener addr backlog dualStack

/-- The address actually bound, which is what a client needs when the port was ephemeral. -/
def Listener.sockName (l : Listener) : IO Std.Net.SocketAddress :=
  Io.sockName l

/-- **Accept, awaited as one of ours.** A failing accept is a value: a listener whose loop has been retired is
not an abort. -/
def Listener.accept (l : Listener) (_hooks : Hooks) : Task.EAsync IO.Error Conn :=
  Io.accept l

/-- **Accept without waiting**, for `serveUntilStopped`'s poll: a connection the loop has already accepted and
no accept has claimed, or `none`. -/
def Listener.tryAccept (l : Listener) : IO (Option Conn) :=
  Io.tryAccept l

/-- Receive up to `size` bytes. `none` is end of stream, which is not a failure. -/
def Conn.recv (c : Conn) (_hooks : Hooks) (size : UInt64 := 65536) : Task.EAsync IO.Error (Option ByteArray) :=
  Io.recv c size

/-- Send one buffer. -/
def Conn.send (c : Conn) (_hooks : Hooks) (data : ByteArray) : Task.EAsync IO.Error Unit :=
  Io.send c data

/-- Send several buffers **as one write**. The buffers go out in order inside one submission, so the peer reads
one segment; the shim copies them into the block the write request owns, which is what it already does for a
single buffer. -/
def Conn.sendAll (c : Conn) (_hooks : Hooks) (data : Array ByteArray) : Task.EAsync IO.Error Unit :=
  Io.sendAll c data

/-- Shut down the write side: how a server says it is done with a connection. The shim closes the connection's
handle on that completion, so the peer reads the end of stream before the socket goes. -/
def Conn.shutdown (c : Conn) (_hooks : Hooks) : Task.EAsync IO.Error Unit :=
  Io.shutdown c

/-- **An accept loop of our own.** It accepts `n` connections — one task each through `background`. On
`MonadAsync`, this is the local route for the initial spawn, not a guarantee of later connection-continuation
affinity: on the ordinary exclusive route, carrier-bound `Conn.serveBody` captures shared delivery in its first
step, so later socket completions may resume on another carrier, and default-context raw completions remain
inline. It accepts from a generic `Listener` and installs no delivery route itself, so a connection it accepts
from a group listener is not owner-placed: owner placement belongs to `Runtime.serveGroupCarriers`, whose
wrapper installs the accepting worker's pinned enqueue before the body's first step. The accept chain itself
stays on the carrier that ran it, and then the loop awaits all bodies.

Awaiting is what makes "the executor holds nothing afterwards" an observation rather than a guess, so this is
the loop the scenario uses. A fire-and-forget variant existed here and was deleted rather than kept: nothing
called it, and an untested export is worse than a missing one, since the driver that will want it can add it
back where it is used.

Each body runs through `Conn.serveBody`, so the connection is closed when the body is done with it. -/
def serveNJoin (hooks : Hooks) (l : Listener) (n : Nat) (body : Conn → Task.EAsync IO.Error Unit) :
    Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let client ← Listener.accept l hooks
    let h ← Task.MonadAsync.spawn (Conn.serveBody body client)
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- The accept-until-stop loop of `serveUntilStopped`: one attempt per iteration, with the accepted connection's
handle registered in a `Registry`, until `Executor.isStopping` — then `Registry.drain` awaits everything still
registered, so the stop is a drain *operation* rather than a `List.forM` in the loop. -/
private partial def serveUntilStoppedLoop (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (clock : Clock) (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (beginStop : Task.Registry (Except IO.Error Unit) → IO (IO Unit))
    (reg : Task.Registry (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  if ← monadLift (e.isStopping : IO Bool) then
    let disarm ← monadLift (beginStop reg)
    Task.EAsync.ofAsync (do
      Task.Registry.drain reg
      disarm)
  else
    match ← monadLift (Listener.tryAccept l : IO (Option Conn)) with
    | some client =>
      let h ← Task.MonadAsync.spawn (Conn.serveBody body client)
      monadLift (Task.Registry.add reg h)
      serveUntilStoppedLoop hooks e l clock interval body beginStop reg
    | none =>
      Task.EAsync.ofAsync (do
        sleep clock interval)
      serveUntilStoppedLoop hooks e l clock interval body beginStop reg

/-- **Accept until the executor is stopping, then finish what is in flight and return.**

A drain in the shape W5 asks for: stop accepting, let the connections already accepted run to completion, and
return only *after* awaiting them — so a driver returns with nothing held rather than with work it will never
run. It takes the executor because the decision it makes is the executor's own flag; `Executor.isStopping` is the
reading, and there is no second copy of it here. The outstanding handles are a `Registry`; the stop is
`Registry.drain`, which takes the membership, clears it, and awaits each handle *outside* the lock.

The trailing `hs` parameter is the loop's initial membership, kept so the signature is unchanged; callers pass
`[]`, and it is seeded into the registry once, at entry, before the loop runs.

**It is exercised, and by a scenario rather than a diagnostic.** The first version of the diagnostic for this loop
— connect, send, stop, read — hung, and the hang was the driver's rather than the loop's: `blockOn` ended as
soon as the pool was empty and the executor was stopping, which abandons a continuation registered on a leaf.
Fixed there, `tests/executor-contract.sh SC10` runs this loop to completion and reads `served=1 echoed=yes
inFlightAfter=0 pendingHooks=0`.

**Polling is the cost, and it is W7's absence showing through.** `tryAccept` is a non-blocking attempt — a read
of the loop's already-accepted connections, not a parked accept — so the loop sleeps `interval` between attempts
instead of parking on a selector. The accept-versus-shutdown choice is exactly a `select`, the interface has none
yet, and the price of not having it is a drain whose latency is one poll interval rather than immediate. That
interval is awaited on `Clock.live hooks`, built once here, so the loop's timing stays the production clock's:
this signature offers no harness-driven drain. -/
def serveUntilStopped (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  monadLift (hs.forM (fun h => Task.Registry.add reg h))
  let clock := Clock.live hooks
  let noDeadline : Task.Registry (Except IO.Error Unit) → IO (IO Unit) := fun _ => pure (pure ())
  serveUntilStoppedLoop hooks e l clock interval body noDeadline reg

/-- **`serveUntilStopped` with a grace deadline.** Once the executor is stopping, the loop arms a
one-shot timer for `grace`: if the drain of in-flight connections has not returned by then, `Io.stop`
retires the loop, which fails parked operations and aborts parked timers, so a handler that would sleep
forever cannot hold shutdown. The timer is disarmed when the drain returns first, so a completed drain
is not followed by an unrelated loop stop. -/
def serveUntilStoppedWithDeadline (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  monadLift (hs.forM (fun h => Task.Registry.add reg h))
  let clock := Clock.live hooks
  let beginStop (reg : Task.Registry (Except IO.Error Unit)) : IO (IO Unit) := do
    let cancel ← Task.Cancel.new
    let atDeadline : IO Unit := do
      let hs ← reg.state.atomically (do return (← get))
      for h in hs do
        LeanIn.Task.Task.cancel h (fun it => e.pushInjectRaw it)
          (.error (.userError "the drain deadline expired"))
      Io.abortAll
    clock.schedule grace cancel atDeadline
    return (Task.Cancel.set cancel : IO Unit)
  serveUntilStoppedLoop hooks e l clock interval body beginStop reg

/-- **An accept loop that waits on the listener instead of polling it.** `Listener.accept` parks until a
connection arrives, so this loop neither sleeps between attempts nor delays an accept by a poll interval: where
`serveUntilStopped` answers a connection up to `interval` late and spends a sleep on every tick, this one is
woken by the arrival itself.

It has **no stop condition**, and that is a consequence rather than an oversight: a parked accept is withdrawn
only by retiring the loop it belongs to (`Io.startListener`'s retire step, when another listener is bound), and
nothing in this loop can retire its own loop — this surface has no `close` on a listener, and `shutdown` is the
write side of a connection, not a listener's. A programme that must stop accepting uses `serveUntilStopped`,
whose stop is a drain over a registry; this loop is for a server that runs until the process is killed.

Each accepted connection is spawned on the accepting worker's own route, and its handle is dropped: nothing
awaits it, and the connection's own end is what retires it. The body runs through `Conn.serveBody`, so the
connection is closed when the body is done with it. -/
partial def serveForever (hooks : Hooks) (l : Listener) (body : Conn → Task.EAsync IO.Error Unit) :
    Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← Task.MonadAsync.spawn (Conn.serveBody body c)
  serveForever hooks l body

/-- The admission loop of `serveBounded`: one admission per iteration, with the handles accepted so
far accumulated, until exactly `n` connections have been served — then every handle is awaited.

A permit is taken before the accept and never after it. `tryAcquire` first, because a free permit must
not pay for a park that would wake it at once; `acquire` only when the bound is full, which parks this
step and resumes it holding the permit, so the accept below always runs with one. A failing accept
releases the permit it was holding before the failure travels, so no failure path can drain the bound. -/
private partial def serveBoundedLoop (hooks : Hooks) (l : Listener) (sem : Task.Sync.Semaphore)
    (serve : Conn → Task.EAsync IO.Error Unit) (i n : Nat)
    (reg : Task.Registry (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  if i ≥ n then
    Task.EAsync.ofAsync (Task.Registry.drain reg)
  else
    if ← monadLift (Task.Sync.Semaphore.tryAcquire sem) then pure ()
    else Task.EAsync.ofAsync (Task.Sync.Semaphore.acquire sem)
    let client ← try
      Listener.accept l hooks
    catch e =>
      -- The release delivers the waiters it wakes on the *releasing* step's own route, so the route of this
      -- step travels with the call.
      let push ← Task.EAsync.ofAsync Task.Async.push
      monadLift (Task.Sync.Semaphore.release sem push)
      throw e
    let h ← Task.MonadAsync.spawn (serve client)
    monadLift (Task.Registry.add reg h)
    serveBoundedLoop hooks l sem serve (i + 1) n reg

/-- **An accept loop with an admission bound.** It serves exactly `n` connections while admitting at
most `bound` at a time: with the bound full the loop parks on the semaphore rather than admitting, and
a connection's permit is released when its body ends, so a place in the bound is returned by every
route out of a body.

That release is the point, and it is total. The body's outcome is read into a value first — `try` for its own
return, a `catch` for its failure — then the permit is released, and only then does a failure travel on. So the
release runs on every path a body can take, none skipped, including the failure. That total is over the body's own
return and failure paths only: under cancellation `Item.fire` skips the whole step, so the release is skipped too
— the limit `decisions.md` D15 records. The accepted connection's own failure is the ordinary case here (a
socket's failure is the value `EAsync` carries), so a body returning `.error` must give its permit back rather
than leaking it; a leak would only *reduce* admissions and so never break the bound, but it would degrade the
bound to a hint.

Every handle is awaited before the function returns (the shape `serveNJoin` has), so a driver returns
with nothing held. The signature matches `serveNJoin`'s, so a caller moves between the two loops by
changing one line; the loop assigns no connection id, so the payload id a body reads is the client's
and an admission ordinal can never be confused with a connection identity.

The semaphore is the right primitive and not merely an available one: the bound is the service's own
obligation, and `Task.Sync.Semaphore` is built for this shape — a wake is a hint and a permit is taken
in the waiter's own step, so the loop can never be handed a permit it then skips. -/
def serveBounded (hooks : Hooks) (l : Listener) (bound : Nat) (n : Nat)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let sem ← monadLift (Task.Sync.Semaphore.new bound)
  let serve (c : Conn) : Task.EAsync IO.Error Unit := do
    let push ← Task.EAsync.ofAsync Task.Async.push
    -- The body's own failure is what this reports, and the permit comes back *before* it travels, so no path
    -- out of a body can leak one. `Conn.serveBody` closes the connection on the same two paths.
    let failed? ← try
        Conn.serveBody body c
        pure none
      catch e => pure (some e)
    monadLift (Task.Sync.Semaphore.release sem push)
    match failed? with
    | none   => pure ()
    | some e => throw e
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  serveBoundedLoop hooks l sem serve 0 n reg

/-- **The loopback address a scenario binds**: `127.0.0.1` and a port. -/
def loopback (port : UInt16 := 0) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

/-! ### The pinned and shared surfaces

The types here state D28's boundary without changing a serving route yet. A pinned computation runs on the
carrier that owns it: `Pinned.spawn` records the spawning carrier on the handle, `Pinned.await` refuses a handle
whose owner is not the step's carrier, and `PinnedConn` refuses an operation on another carrier. Crossing off
that carrier is explicit: `Shared` is a computation that may run anywhere, `Pinned.detach` starts one on the
shared route, and `Pinned.awaitShared` waits for its handle and enqueues the continuation back on the owner's
pinned lane. The generic `Task.Async.await` does not see either handle, so an ordinary await cannot cross the
boundary by accident. -/

/-- **The carrier a pinned computation belongs to, and the verb that hands work back to it.** `postOwner`
is the foreign-safe owner push: it may be called from any thread, takes the owner's pinned lane and its
readiness bit, and wakes the owning loop. A serving route builds it from the executor's pinned foreign verb, or
from the pinned connection's installed route (`PinnedConn.env`). -/
structure PinnedEnv where
  /-- The carrier that owns the computation. -/
  owner : Nat
  /-- Enqueue an item on `owner`'s pinned lane from any thread. -/
  postOwner : Task.Item → IO Unit

/-- **A computation that belongs to one carrier.** Its steps are ordinary `Task.EAsync`, but the handles it
spawns record their owner and the operations refuse to cross carriers. The computation is not publicly
eliminable: a serving route in this module runs it, and a handler composes it through this surface. -/
structure Pinned (α : Type) where
  private mk ::
  /-- The computation at the failure-as-value layer, under the carrier environment a route supplied. Private:
  an external caller cannot take the raw computation out of the boundary. -/
  private run : PinnedEnv → Task.EAsync IO.Error α

/-- **A computation that may run on any carrier.** The explicit other side of the boundary: `Pinned.detach`
starts one on the shared route and gives back a `SharedTask`. -/
structure Shared (α : Type) where
  /-- The computation. Unlike `Pinned`, nothing about it is tied to the spawning carrier's queue. -/
  run : Task.Async α

/-- Wrap a computation as explicitly shared. -/
def Shared.ofAsync (a : Task.Async α) : Shared α := ⟨a⟩

/-- **A handle to a pinned computation.** Its owner is the carrier that spawned it. The underlying task is
private, so generic `Task.Async.await` cannot reach it: only `Pinned.await`, on the owner, may wait for it. -/
structure PinnedTask (α : Type) where
  private mk ::
  private task : Task.Task (Except IO.Error α)
  private ownerWorker : Nat

/-- The carrier that owns this pinned handle. -/
def PinnedTask.owner (t : PinnedTask α) : Nat := t.ownerWorker

/-- **A handle to explicitly shared work.** Awaiting one from pinned code is the explicit crossing
`Pinned.awaitShared`; the handle is not a `Task.Task`, so no ordinary await can take it. -/
structure SharedTask (α : Type) where
  private mk ::
  private task : Task.Task α

namespace Pinned

/-- The internal constructor from the failure-as-value layer. The public surface composes through the instances
below and the operations in this namespace. -/
private def ofEAsync (a : Task.EAsync IO.Error α) : Pinned α := ⟨fun _ => a⟩

/-- The internal constructor for a step that needs the carrier environment. -/
private def ofStep (step : PinnedEnv → (Except IO.Error α → Task.Ctx → IO Unit) → Task.Ctx → IO Unit) :
    Pinned α := ⟨fun env => ⟨step env⟩⟩

instance : Monad Pinned where
  pure v := ofEAsync (pure v)
  bind a f := ⟨fun env => do
    let v ← a.run env
    (f v).run env⟩

instance : MonadExcept IO.Error Pinned where
  throw e := ofEAsync (throw e)
  tryCatch a h := ⟨fun env => try a.run env catch e => (h e).run env⟩

instance : MonadLift IO Pinned where
  monadLift act := ofEAsync (monadLift act)

instance : MonadLift BaseIO Pinned where
  monadLift act := ofEAsync (monadLift act)

/-- **The owner check every pinned operation states.** A step has a carrier identity only when the runtime
built its context with `Ctx.at`/`Ctx.rebind`; a synthetic context reads as unbound and is refused rather than
trusted. The `String` names the operation in the failure, so a refused crossing says which verb refused it. -/
private def ownerError (ctx : Task.Ctx) (owner : Nat) (what : String) : Option IO.Error :=
  match ctx.worker? with
  | some w =>
      if w == owner then none
      else some (.userError s!"{what}: this step runs on carrier {w}, and the pinned work belongs to carrier {owner}")
  | none =>
      some (.userError s!"{what}: the pinned work belongs to carrier {owner}, and this step has no carrier identity")

/-- The same check for a connection operation: the step must run under the computation's owner, and the
connection must belong to that same owner. A connection captured from another carrier's body and used here is
refused rather than allowed to route its completions elsewhere. -/
private def connectionOwnerError (ctx : Task.Ctx) (env : PinnedEnv) (connectionOwner : Nat)
    (what : String) : Option IO.Error :=
  match ownerError ctx env.owner what with
  | some e => some e
  | none =>
      if connectionOwner == env.owner then none
      else some (.userError s!"{what}: the connection belongs to carrier {connectionOwner}, and this computation belongs to carrier {env.owner}")

/-- **Await a pinned handle on its owner.** The owner check is a `Nat` compare against the context the runtime
built; a foreign step gets a loud failure rather than a shared wait that would resume the rest of the computation
off its carrier. A handle owned by this carrier awaits exactly as `Task.Async.await` does. -/
def await (t : PinnedTask α) : Pinned α := ofStep fun env k ctx => do
  match ownerError ctx env.owner "Pinned.await" with
  | some e => k (.error e) ctx
  | none =>
      if t.ownerWorker == env.owner then
        (Task.Async.await t.task).step k ctx
      else
        k (.error (.userError s!"Pinned.await: the handle belongs to carrier {t.ownerWorker}, and this computation belongs to carrier {env.owner}")) ctx

/-- **Start a pinned child on the current carrier.** The child's first step is enqueued on the owner's pinned
lane through the environment's foreign-safe verb, so it starts on the owning carrier even though the push may be
made from a context that does not own that queue; the handle records the carrier, and later awaits of it are
owner-checked. -/
def spawn (a : Pinned α) : Pinned (PinnedTask α) := ofStep fun env k ctx => do
  match ownerError ctx env.owner "Pinned.spawn" with
  | some e => k (.error e) ctx
  | none =>
      let cell ← Task.Join.new
      let cancel ← Task.Cancel.new
      env.postOwner (Task.Item.ofIndexed (some cancel) (fun i =>
        (a.run env).step (fun r ctx' => Task.settleCompleted ⟨cell, cancel⟩ ctx'.resume r)
                         { (ctx.rebind i) with cancel := cancel }))
      k (.ok ⟨⟨cell, cancel⟩, env.owner⟩) ctx

/-- **Cancel a pinned handle as an owner item.** The cancellation is enqueued on the owner's pinned lane rather
than run in the cancelling step, so the step that requests it never writes the handle's cell; the owner runs
the token check, the runtime's pre-settlement phase and the cell write. Only a step on the handle's carrier may
request it — a foreign request is refused with the same loud failure as `Pinned.await`. -/
def cancel (t : PinnedTask α) (e : IO.Error) : Pinned Unit := ofStep fun env k ctx => do
  match ownerError ctx env.owner "Pinned.cancel" with
  | some err => k (.error err) ctx
  | none =>
      if t.ownerWorker != env.owner then
        k (.error (.userError s!"Pinned.cancel: the handle belongs to carrier {t.ownerWorker}, and this computation belongs to carrier {env.owner}")) ctx
      else do
        env.postOwner (Task.Item.ofAction
          (Task.cancel t.task (ctx.routeAt env.owner) (.error e)))
        k (.ok ()) ctx

/-- **Detach work onto the shared surface.** The child's first step is enqueued on the shared inject, so any
carrier may take it, and the handle is a `SharedTask` rather than a `PinnedTask`: crossing back requires
`Pinned.awaitShared`. -/
def detach (a : Shared α) : Pinned (SharedTask α) := ofStep fun env k ctx => do
  match ownerError ctx env.owner "Pinned.detach" with
  | some e => k (.error e) ctx
  | none =>
      let cell ← Task.Join.new
      let cancel ← Task.Cancel.new
      ctx.resumeShared (Task.Item.ofIndexed (some cancel) (fun i =>
        a.run.step (fun v ctx' => Task.settleCompleted ⟨cell, cancel⟩ ctx'.resume v)
                   { (ctx.rebind i) with cancel := cancel }))
      k (.ok ⟨⟨cell, cancel⟩⟩) ctx

/-- **Wait for explicitly shared work from pinned code.** The shared completion arrives on whichever carrier
resolved it; its continuation is then enqueued on the owner's pinned lane through the environment's foreign-safe
verb, so the pinned computation resumes on its carrier rather than where the shared work happened to finish. A
step with no carrier identity is refused: there is no owner to return to. -/
def awaitShared (t : SharedTask α) : Pinned α := ofStep fun env k ctx => do
  match ownerError ctx env.owner "Pinned.awaitShared" with
  | some e => k (.error e) ctx
  | none =>
      match ← Task.Join.value? t.task.cell with
      | some v => k (.ok v) ctx
      | none =>
          Task.Join.onReady t.task.cell ctx fun v _ =>
            env.postOwner (Task.Item.ofDeferred ctx (fun ctx' => k (.ok v) ctx'))

instance : MonadAwait Pinned where
  Handle := PinnedTask
  await  := await

instance : MonadAsync Pinned where
  spawn := spawn

end Pinned

/-- **A connection a pinned serving route handed to its body.** The constructor is private and `adopt` requires
a connection whose completions already belong to its accepting loop's owner, so holding one is evidence that
its operations take the owner route rather than the shared one. -/
structure PinnedConn where
  private mk ::
  private conn : Conn
  private ownerWorker : Nat

/-- The carrier that owns this pinned connection. -/
def PinnedConn.owner (c : PinnedConn) : Nat := c.ownerWorker

namespace PinnedConn

/-- **Adopt an accepted connection into the pinned surface.** The connection's installed route records its
owner, and this step's carrier must be that owner: a mismatch is refused loudly rather than letting the body
run under a carrier that would have to take the foreign path for every completion. The connection must also be
marked pinned (`Conn.markPinned`) with a route installed; an ordinary connection is refused. -/
def adopt (c : Conn) : Pinned PinnedConn := Pinned.ofStep fun env k ctx => do
  match Pinned.ownerError ctx env.owner "PinnedConn.adopt" with
  | some e => k (.error e) ctx
  | none =>
      match ← Conn.pinnedOwner? c with
      | some owner =>
          if owner == env.owner then
            k (.ok ⟨c, owner⟩) ctx
          else
            k (.error (.userError s!"PinnedConn.adopt: the connection belongs to carrier {owner}, and this computation belongs to carrier {env.owner}")) ctx
      | none =>
          k (.error (.userError "PinnedConn.adopt: the connection is not pinned to a carrier")) ctx

/-- **The environment a serving route runs this connection's body under.** `postOwner` is the connection's
installed foreign verb, so it is safe to call from the shared completion that `Pinned.awaitShared` returns on. -/
def env (c : PinnedConn) : PinnedEnv :=
  { owner := c.ownerWorker, postOwner := fun it => Conn.postOwner c.conn it }

/-- Receive up to `size` bytes, owned by the connection's carrier. `none` is end of stream. -/
def recv (c : PinnedConn) (hooks : Hooks) (size : UInt64 := 65536) :
    Pinned (Option ByteArray) := Pinned.ofStep fun env k ctx => do
  match Pinned.connectionOwnerError ctx env c.ownerWorker "PinnedConn.recv" with
  | some e => k (.error e) ctx
  | none   => (Conn.recv c.conn hooks size).step k ctx

/-- Send one buffer, owned by the connection's carrier. -/
def send (c : PinnedConn) (hooks : Hooks) (data : ByteArray) :
    Pinned Unit := Pinned.ofStep fun env k ctx => do
  match Pinned.connectionOwnerError ctx env c.ownerWorker "PinnedConn.send" with
  | some e => k (.error e) ctx
  | none   => (Conn.send c.conn hooks data).step k ctx

/-- Send several buffers as one write, owned by the connection's carrier. -/
def sendAll (c : PinnedConn) (hooks : Hooks) (data : Array ByteArray) :
    Pinned Unit := Pinned.ofStep fun env k ctx => do
  match Pinned.connectionOwnerError ctx env c.ownerWorker "PinnedConn.sendAll" with
  | some e => k (.error e) ctx
  | none   => (Conn.sendAll c.conn hooks data).step k ctx

/-- Shut down the write side, owned by the connection's carrier. -/
def shutdown (c : PinnedConn) (hooks : Hooks) :
    Pinned Unit := Pinned.ofStep fun env k ctx => do
  match Pinned.connectionOwnerError ctx env c.ownerWorker "PinnedConn.shutdown" with
  | some e => k (.error e) ctx
  | none   => (Conn.shutdown c.conn hooks).step k ctx

end PinnedConn

end LeanIn.Runtime

end
