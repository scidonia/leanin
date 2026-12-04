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
shared delivery in its first step, so raw socket completions enqueue their continuation for a carrier. A pinned
serving route is the explicit exception: `Runtime.serveGroupCarriers` and the pinned single-listener routes install
the accepting worker's enqueue with `Conn.setDelivery` before the body's first step, so its raw and awaited
completions are enqueued for that carrier and resume on its owner, whichever thread delivered them. The route has
two verbs: the owning carrier's own loop callback takes the lane alone (no readiness bit, no wake), while a
delivery from another thread — a timeout on a timer thread, a sibling acceptor's abort — sets the owner's
readiness bit and wakes its loop. A group listener served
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
-/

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

/-- **An accept loop of our own**, with the connection launch supplied by the route's pinned or shared half. It
accepts `n` connections and hands each to `launch`, which returns the handle the registry joins; on `MonadAsync`
the initial spawn follows the launching step's route. It awaits all bodies, so "the executor holds nothing
afterwards" is an observation rather than a guess. Each body runs through `Conn.serveBody`, so the connection is
closed when the body is done with it. -/
private def serveNJoinWith (hooks : Hooks) (l : Listener) (n : Nat)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit))) :
    Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let client ← Listener.accept l hooks
    let h ← launch client
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- The accept-until-stop loop of `serveUntilStopped`: one attempt per iteration, with the accepted connection's
handle registered in a `Registry`, until `Executor.isStopping` — then `Registry.drain` awaits everything still
registered, so the stop is a drain *operation* rather than a `List.forM` in the loop. -/
private partial def serveUntilStoppedLoop (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (clock : Clock) (interval : Std.Time.Millisecond.Offset)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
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
      let h ← launch client
      monadLift (Task.Registry.add reg h)
      serveUntilStoppedLoop hooks e l clock interval launch beginStop reg
    | none =>
      Task.EAsync.ofAsync (do
        sleep clock interval)
      serveUntilStoppedLoop hooks e l clock interval launch beginStop reg

/-- **Accept until the executor is stopping, then finish what is in flight and return** — the loop shared by
the pinned and shared stop routes.

A drain in the shape W5 asks for: stop accepting, let the connections already accepted run to completion, and
return only *after* awaiting them — so a driver returns with nothing held rather than with work it will never
run. It takes the executor because the decision it makes is the executor's own flag; `Executor.isStopping` is the
reading, and there is no second copy of it here. The outstanding handles are a `Registry`; the stop is
`Registry.drain`, which takes the membership, clears it, and awaits each handle *outside* the lock.

The trailing `hs` parameter is the loop's initial shared membership: each computation is spawned on the shared
inject and seeded into the registry once, at entry, before the loop runs. Callers pass `[]`.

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
private def serveUntilStoppedWith (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    (hs : List (Task.EAsync IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for a in hs do
    let h ← monadLift (spawnShared e a)
    monadLift (Task.Registry.add reg h)
  let clock := Clock.live hooks
  let noDeadline : Task.Registry (Except IO.Error Unit) → IO (IO Unit) := fun _ => pure (pure ())
  serveUntilStoppedLoop hooks e l clock interval launch noDeadline reg

/-- **The grace-deadline stop loop** shared by the pinned and shared variants. Once the executor is stopping,
the loop arms a one-shot timer for `grace`: if the drain of in-flight connections has not returned by then,
`Io.stop` retires the loop, which fails parked operations and aborts parked timers, so a handler that would
sleep forever cannot hold shutdown. The timer is disarmed when the drain returns first, so a completed drain
is not followed by an unrelated loop stop. -/
private def serveUntilStoppedWithDeadlineWith (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    (hs : List (Task.EAsync IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for a in hs do
    let h ← monadLift (spawnShared e a)
    monadLift (Task.Registry.add reg h)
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
  serveUntilStoppedLoop hooks e l clock interval launch beginStop reg

/-- **An accept loop that waits on the listener instead of polling it**, with the connection launch supplied by
the route's pinned or shared half. `Listener.accept` parks until a connection arrives, so this loop neither
sleeps between attempts nor delays an accept by a poll interval: where `serveUntilStopped` answers a connection
up to `interval` late and spends a sleep on every tick, this one is woken by the arrival itself.

It has **no stop condition**, and that is a consequence rather than an oversight: a parked accept is withdrawn
only by retiring the loop it belongs to (`Io.startListener`'s retire step, when another listener is bound), and
nothing in this loop can retire its own loop — this surface has no `close` on a listener, and `shutdown` is the
write side of a connection, not a listener's. A programme that must stop accepting uses `serveUntilStopped`,
whose stop is a drain over a registry; this loop is for a server that runs until the process is killed.

Each accepted connection is spawned through `launch`, and its handle is dropped: nothing awaits it, and the
connection's own end is what retires it. The body runs through `Conn.serveBody`, so the connection is closed
when the body is done with it. -/
private partial def serveForeverWith (hooks : Hooks) (l : Listener)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit))) :
    Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← launch c
  serveForeverWith hooks l launch

/-- The admission loop of `serveBounded`: one admission per iteration, with the handles accepted so
far accumulated, until exactly `n` connections have been served — then every handle is awaited.

A permit is taken before the accept and never after it. `tryAcquire` first, because a free permit must
not pay for a park that would wake it at once; `acquire` only when the bound is full, which parks this
step and resumes it holding the permit, so the accept below always runs with one. A failing accept
releases the permit it was holding before the failure travels, so no failure path can drain the bound. -/
private partial def serveBoundedLoop (hooks : Hooks) (l : Listener) (sem : Task.Sync.Semaphore)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit))) (i n : Nat)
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
    let h ← launch client
    monadLift (Task.Registry.add reg h)
    serveBoundedLoop hooks l sem launch (i + 1) n reg

/-- **The admission loop shared by the pinned and shared bounded routes.** It serves exactly `n` connections
while admitting at most `bound` at a time: with the bound full the loop parks on the semaphore rather than
admitting, and a connection's permit is released when its body ends, so a place in the bound is returned by
every route out of a body.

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
private def serveBoundedWith (hooks : Hooks) (l : Listener) (sem : Task.Sync.Semaphore) (n : Nat)
    (launch : Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit))) :
    Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  serveBoundedLoop hooks l sem launch 0 n reg

/-- **The loopback address a scenario binds**: `127.0.0.1` and a port. -/
def loopback (port : UInt16 := 0) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

/-! ### The pinned and shared boundary

D28's stage-3 boundary, stated as types and the composition surface a pinned handler is written against. A
`Pinned` computation belongs to one carrier: it carries that carrier's environment, and the pinned serving route
supplies one. `Shared` is the explicit other side — a computation with no carrier identity — and `PinnedConn` is
a connection whose completions are already routed to its accepting carrier. `PinnedEnv` is the carrier
environment a route supplies.

A pinned or shared value carries only an opaque representation token: its constructor and field are private to
this module, the token's own implementation sits behind an opaque spec, and no public operation turns the token
back into a computation. The raw `Task.EAsync` behind a `Pinned` therefore never leaves the boundary, and a
`PinnedEnv` exposes no posting verb. `PinnedConn.adopt` is the operation that turns a pinned connection into the
`Conn` a pinned body uses: it compares the connection's installed route owner, read with `Conn.pinnedOwner?`,
against the step's `Task.Ctx.worker?` and refuses an absent route, an unknown identity and a foreign step. That
observation is read-only — it reaches neither the route's verbs nor any posting primitive. Pinned child work is
an opaque `PinnedTask`: `Pinned.spawn` posts the child's first step to the owner's lane, `Pinned.await` waits for
a child on the same-owner path, and `Pinned.cancel` posts the cancellation as an owner item. The handle exposes
neither its task nor its owner index, so child work leaves the boundary only through those operations. `Pinned.await`
accepts only a handle its own carrier owns: a foreign handle fails loudly on the failure channel rather than
being awaited across carriers. The two explicit computation crossings are `Pinned.detach`, which hands a pinned
child handle to shared code as a `Shared` value, and `Pinned.awaitShared`, which awaits explicitly shared work
inside pinned work. The serving routes are defined beside the operations that need them; this block states the
type boundary and changes no route. -/

/-- The implementation behind `PinnedEnv`: the carrier that owns a pinned computation, and the verb that hands
work back to that carrier's lane from a thread that is not running its step. -/
private structure PinnedEnvImpl where
  /-- The carrier that owns the pinned computation. -/
  owner : Nat
  /-- Enqueue an item on `owner`'s pinned lane from any thread, including the owning loop wake. -/
  postOwner : Task.Item → IO Unit

namespace PinnedEnv

/-- The operations behind an environment, kept in a private spec so the public type has no public eliminator:
no `cases` can reach the owner or the posting verb behind an environment. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : PinnedEnvImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → PinnedEnvImpl

private def specImpl : Spec where
  ty := PinnedEnvImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end PinnedEnv

/-- **The environment a pinned serving route supplies to a pinned computation.** Opaque: a caller can neither
build one nor read the carrier index or the posting verb out of one. The owner index recorded here is an
identity for the computation's own checks, not a capability a caller can use to post work elsewhere. -/
public def PinnedEnv : Type := (PinnedEnv.spec).ty

namespace PinnedEnv

private def toImpl (e : PinnedEnv) : PinnedEnvImpl := (spec).toImpl e

end PinnedEnv

/-- The implementation behind a pinned computation: the failure-as-value computation, run under the environment
its serving route supplied. -/
private structure PinnedImpl (α : Type) where
  run : PinnedEnvImpl → Task.EAsync IO.Error α

/-- The operations behind the representation token of a pinned computation, kept in a private spec. The token
itself is a public type so it can be the field of the public wrapper, but only this module can build or read
one. -/
private structure PinnedReprSpec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : PinnedImpl α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → PinnedImpl α

namespace Pinned

private def reprSpecImpl (α : Type) : PinnedReprSpec α where
  ty := PinnedImpl α
  ofImpl := id
  toImpl := id

private opaque reprSpec (α : Type) : PinnedReprSpec α := reprSpecImpl α

end Pinned

/-- The opaque representation token behind a pinned computation. It has no public constructor, operation or
eliminator: it exists so the public wrapper below can keep the computation in a private field whose type is
nameable, and nothing a caller can write turns one back into a computation. -/
public def Pinned.Repr (α : Type) : Type := (Pinned.reprSpec α).ty

/-- **A computation that belongs to one carrier.** It is written against the pinned surface and handed to a
pinned serving route; the route supplies the carrier environment and runs it. The constructor and the field are
private. The generated structure eliminators can reach only the opaque `Pinned.Repr` token, which has no public
operation, so a caller cannot take pinned work out of the boundary and run it on the shared route. -/
public structure Pinned (α : Type) where
  private mk ::
  private repr : Pinned.Repr α

namespace Pinned

private def ofRepr {α : Type} (r : Pinned.Repr α) : Pinned α := ⟨r⟩

private def toRepr {α : Type} (p : Pinned α) : Pinned.Repr α := p.repr

private def mkRepr {α : Type} (run : PinnedEnvImpl → Task.EAsync IO.Error α) : Pinned.Repr α :=
  (reprSpec α).ofImpl ⟨run⟩

private def runRepr {α : Type} (r : Pinned.Repr α) : PinnedEnvImpl → Task.EAsync IO.Error α :=
  ((reprSpec α).toImpl r).run

/-- **Run the computation under the environment its route supplies.** Private on purpose: a public runner
returning the raw `Task.EAsync` would be the off-carrier escape this boundary exists to close. -/
private def run {α : Type} (p : Pinned α) (env : PinnedEnv) : Task.EAsync IO.Error α :=
  runRepr (toRepr p) (PinnedEnv.toImpl env)

private def pureRepr {α : Type} (v : α) : Pinned.Repr α := mkRepr fun _ => pure v

/-- `pure` for the pinned surface: a value-producing step, with nothing to schedule. -/
public def pure {α : Type} (v : α) : Pinned α := ofRepr (pureRepr v)

private def bindRepr {α β : Type} (a : Pinned α) (f : α → Pinned β) : Pinned.Repr β :=
  mkRepr fun env => do
    let v ← runRepr (toRepr a) env
    runRepr (toRepr (f v)) env

/-- Sequence two pinned steps on the carrier. -/
public def bind {α β : Type} (a : Pinned α) (f : α → Pinned β) : Pinned β := ofRepr (bindRepr a f)

private def throwRepr {α : Type} (e : IO.Error) : Pinned.Repr α := mkRepr fun _ => throw e

/-- Fail on the route body's `Task.EAsync IO.Error` channel, as a handler does. -/
public def throw {α : Type} (e : IO.Error) : Pinned α := ofRepr (throwRepr e)

private def tryCatchRepr {α : Type} (a : Pinned α) (h : IO.Error → Pinned α) : Pinned.Repr α :=
  mkRepr fun env => try runRepr (toRepr a) env catch e => runRepr (toRepr (h e)) env

/-- Handle a failure at the failure-as-value layer. -/
public def tryCatch {α : Type} (a : Pinned α) (h : IO.Error → Pinned α) : Pinned α :=
  ofRepr (tryCatchRepr a h)

private def ofIORepr {α : Type} (act : IO α) : Pinned.Repr α := mkRepr fun _ => monadLift act

/-- An `IO` action is a pinned step; which carrier runs it is the route's decision, not the action's. -/
public def ofIO {α : Type} (act : IO α) : Pinned α := ofRepr (ofIORepr act)

private def ofBaseIORepr {α : Type} (act : BaseIO α) : Pinned.Repr α := mkRepr fun _ => monadLift act

/-- The runtime's `BaseIO` primitives are pinned steps for the same reason. -/
public def ofBaseIO {α : Type} (act : BaseIO α) : Pinned α := ofRepr (ofBaseIORepr act)

@[expose, instance_reducible] public def instMonadPinned : Monad Pinned where
  pure := Pinned.pure
  bind := Pinned.bind

@[expose, instance_reducible] public def instMonadExceptPinned : MonadExcept IO.Error Pinned where
  throw := Pinned.throw
  tryCatch := Pinned.tryCatch

@[expose, instance_reducible] public def instMonadLiftIOPinned : MonadLift IO Pinned where
  monadLift := Pinned.ofIO

@[expose, instance_reducible] public def instMonadLiftBaseIOPinned : MonadLift BaseIO Pinned where
  monadLift := Pinned.ofBaseIO

attribute [instance] instMonadPinned instMonadExceptPinned instMonadLiftIOPinned instMonadLiftBaseIOPinned

end Pinned

/-- The implementation behind a pinned child handle: the child's failure-as-value task, and the carrier that
owns it. Both fields stay behind the private spec below. -/
private structure PinnedTaskImpl (α : Type) where
  task : Task.Task (Except IO.Error α)
  ownerWorker : Nat

/-- The operations behind a pinned child handle, kept in a private spec so the public type has no public
eliminator: no `cases` can reach the child's task or the owner recorded with it. -/
private structure PinnedTaskSpec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : PinnedTaskImpl α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → PinnedTaskImpl α

namespace PinnedTask

private def specImpl (α : Type) : PinnedTaskSpec α where
  ty := PinnedTaskImpl α
  ofImpl := id
  toImpl := id

private opaque spec (α : Type) : PinnedTaskSpec α := specImpl α

end PinnedTask

/-- **A handle to a pinned child computation.** Opaque: the child's task and the carrier that owns it stay behind
the private spec, so a caller can neither build one nor take the raw task or the owner index out of one.
`Pinned.spawn` returns one, `Pinned.await` waits for it, and `Pinned.cancel` requests its cancellation as an item
on its owner. -/
public def PinnedTask (α : Type) : Type := (PinnedTask.spec α).ty

namespace PinnedTask

private def ofImpl {α : Type} (t : PinnedTaskImpl α) : PinnedTask α := (spec α).ofImpl t

private def toImpl {α : Type} (t : PinnedTask α) : PinnedTaskImpl α := (spec α).toImpl t

private def make {α : Type} (task : Task.Task (Except IO.Error α)) (owner : Nat) : PinnedTask α :=
  ofImpl ⟨task, owner⟩

end PinnedTask

namespace Pinned

/-- The carrier identity a pinned operation requires: the step must have been given one by the runtime, and it
must be the carrier the computation belongs to. An identity-less step is refused rather than trusted, because
its `worker` default is not an identity. -/
private def carrierError (ctx : Task.Ctx) (owner : Nat) (what : String) : Option IO.Error :=
  match ctx.worker? with
  | some w =>
      if w == owner then none
      else some (.userError
        s!"{what}: this step runs on carrier {w}, and the pinned computation belongs to carrier {owner}")
  | none =>
      some (.userError
        s!"{what}: this step has no carrier identity, and the pinned computation belongs to carrier {owner}")

/-- **A child computation's first step as an item on the owner's lane.** The item is posted through the
environment's owner verb, so it lands on that carrier's lane whichever thread issues the push; the fire index is
that carrier, which is what `rebind` installs as the child's own identity. The child mints its own token and
inherits the ambient context, and its completion settles the handle first-wins, so a cancellation and a
completion write the cell once. -/
private def spawnRepr {α : Type} (a : Pinned α) : Pinned.Repr (PinnedTask α) :=
  mkRepr fun env => ⟨fun k ctx => do
    match carrierError ctx env.owner "Pinned.spawn" with
    | some e => k (.error e) ctx
    | none => do
        let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error α)))
        let cancel ← Task.Cancel.new
        env.postOwner (Task.Item.ofIndexed (some cancel) (fun i =>
          (runRepr (toRepr a) env).step
            (fun r ctx' => Task.settleCompleted ⟨cell, cancel⟩ ctx'.resume r)
            { ctx.rebind i with cancel := cancel }))
        k (.ok (PinnedTask.make ⟨cell, cancel⟩ env.owner)) ctx⟩

/-- **Wait for a pinned child on the carrier that owns it.** The step must carry a carrier identity, the pinned
computation must belong to that carrier, and the handle must belong to the same one; then the handle's completion
is delivered on the route of the step that resolves it, which is the owner for a child `Pinned.spawn` started
there. A handle owned by another carrier is refused instead of awaited: waiting for it here would let this
computation's continuation resume on the other carrier's route without saying so, and crossing that way is what
`Pinned.detach`/`Pinned.awaitShared` are for. The comparison is between `Nat` identities — the step's
`Task.Ctx.worker?`, the computation's owner and the handle's owner — never an OS thread id. -/
private def awaitRepr {α : Type} (t : PinnedTask α) : Pinned.Repr α :=
  mkRepr fun env => ⟨fun k ctx =>
    let h := PinnedTask.toImpl t
    match carrierError ctx env.owner "Pinned.await" with
    | some e => k (.error e) ctx
    | none =>
        if h.ownerWorker != env.owner then
          k (.error (.userError
            s!"Pinned.await: the handle belongs to carrier {h.ownerWorker}, and this computation belongs to carrier {env.owner}; awaiting another carrier's work is the explicit shared crossing")) ctx
        else
          (Task.Async.await h.task).step k ctx⟩

/-- **Cancel a pinned child as an owner item.** The requesting step must be the carrier the handle belongs to;
the settlement itself is posted to that carrier's lane through the environment's owner verb, so the token check,
the runtime's pre-settlement phase and the cell write run as an item on the owner rather than inside the
cancelling step. The failure value is the caller's, as `Task.cancel`'s is. -/
private def cancelRepr {α : Type} (t : PinnedTask α) (e : IO.Error) : Pinned.Repr Unit :=
  mkRepr fun env => ⟨fun k ctx => do
    let h := PinnedTask.toImpl t
    match carrierError ctx env.owner "Pinned.cancel" with
    | some err => k (.error err) ctx
    | none =>
        if h.ownerWorker != env.owner then
          k (.error (.userError
            s!"Pinned.cancel: the handle belongs to carrier {h.ownerWorker}, and this computation belongs to carrier {env.owner}")) ctx
        else do
          env.postOwner (Task.Item.ofAction
            (Task.Task.cancel h.task (ctx.routeAt env.owner) (.error e)))
          k (.ok ()) ctx⟩

/-- **Start pinned child work on the carrier that owns the computation.** The child's first step is posted
through the environment's owner verb onto that carrier's lane; the step requesting the spawn must already be on
the owning carrier, so a pinned computation cannot push child work onto another carrier through this operation.
The returned handle records the owner, and `Pinned.await` waits for it. -/
public def spawn {α : Type} (a : Pinned α) : Pinned (PinnedTask α) := ofRepr (spawnRepr a)

/-- **Await a pinned child on the carrier that owns it.** This is the same-owner path: the step, the computation
and the handle must share one carrier identity, and the wait follows the route the completing step delivers
through, which for spawned pinned work is the owner. A foreign handle, or a step with no carrier identity, fails
loudly on the `IO.Error` channel rather than being awaited here. -/
public def await {α : Type} (t : PinnedTask α) : Pinned α := ofRepr (awaitRepr t)

/-- **Request cancellation of a pinned child as an item on its owner.** The step making the request must be on
that owner, and the settlement runs as an owner item rather than in the requesting step. -/
public def cancel {α : Type} (t : PinnedTask α) (e : IO.Error) : Pinned Unit :=
  ofRepr (cancelRepr t e)

end Pinned

/-- The implementation behind a shared computation: an ordinary computation with no carrier identity. -/
private structure SharedImpl (α : Type) where
  run : Task.Async α

/-- The operations behind the representation token of a shared computation, kept in a private spec. -/
private structure SharedReprSpec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : SharedImpl α → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → SharedImpl α

namespace Shared

private def reprSpecImpl (α : Type) : SharedReprSpec α where
  ty := SharedImpl α
  ofImpl := id
  toImpl := id

private opaque reprSpec (α : Type) : SharedReprSpec α := reprSpecImpl α

end Shared

/-- The opaque representation token behind a shared computation; see `Pinned.Repr`. -/
public def Shared.Repr (α : Type) : Type := (Shared.reprSpec α).ty

/-- **A computation that may run on any carrier: the explicit shared side of the boundary.** It is a distinct
type rather than a bare `Task.Async`, so the pinned surface cannot await one without the explicit crossing
operation, and a caller builds one through `Shared.ofAsync`. Its constructor and field are private, and the
generated eliminators reach only the opaque `Shared.Repr` token. -/
public structure Shared (α : Type) where
  private mk ::
  private repr : Shared.Repr α

namespace Shared

private def ofRepr {α : Type} (r : Shared.Repr α) : Shared α := ⟨r⟩

private def toRepr {α : Type} (s : Shared α) : Shared.Repr α := s.repr

private def mkRepr {α : Type} (a : Task.Async α) : Shared.Repr α := (reprSpec α).ofImpl ⟨a⟩

private def toImpl {α : Type} (s : Shared α) : SharedImpl α := (reprSpec α).toImpl (toRepr s)

/-- **Wrap an ordinary computation as explicitly shared work.** This is the declared way to say that work has
no carrier identity. -/
public def ofAsync {α : Type} (a : Task.Async α) : Shared α := ofRepr (mkRepr a)

end Shared

namespace Pinned

private def detachRepr {α : Type} (t : PinnedTask α) : Shared.Repr (Except IO.Error α) :=
  Shared.mkRepr (Task.Async.await (PinnedTask.toImpl t).task)

/-- **Hand a pinned child handle to shared code.** The only way a pinned handle leaves the carrier boundary is
this explicit crossing: the returned value is the shared type, not a raw task, so awaiting it is a visible
decision made by whoever received it rather than something a pinned step can do by accident. Detaching moves no
execution: the child still runs where `Pinned.spawn` put it, and the handle's completion is observed through the
shared await. -/
public def detach {α : Type} (t : PinnedTask α) : Shared (Except IO.Error α) :=
  Shared.ofRepr (detachRepr t)

private def awaitSharedRepr {α : Type} (s : Shared (Except IO.Error α)) : Pinned.Repr α :=
  mkRepr fun _ => (Shared.toImpl s).run

/-- **Await explicitly shared work inside pinned work.** The value must have been declared shared (built with
`Shared.ofAsync` or returned by `Pinned.detach`), so waiting for work that has no carrier identity — and
therefore resuming wherever that work completes — is the caller's stated choice. The pinned surface offers no
other way to wait for a computation outside the carrier, and `Pinned.await` refuses a foreign handle rather than
becoming one. -/
public def awaitShared {α : Type} (s : Shared (Except IO.Error α)) : Pinned α :=
  ofRepr (awaitSharedRepr s)

end Pinned

/-- The implementation behind `PinnedConn`: the accepted connection and the carrier its route already belongs
to. -/
private structure PinnedConnImpl where
  conn : Conn
  ownerWorker : Nat

namespace PinnedConn

/-- The operations behind a pinned connection, kept in a private spec so the public type has no public
eliminator: no `cases` can reach the connection or the owner recorded with it. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation value a constructor produced. -/
  ofImpl : PinnedConnImpl → ty
  /-- Unwrap a value for an operation inside this module. -/
  toImpl : ty → PinnedConnImpl

private def specImpl : Spec where
  ty := PinnedConnImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end PinnedConn

/-- **A connection a pinned serving route handed to its body.** Opaque: a caller cannot build one, read the
connection out of one, or reach the owner index recorded with it, so holding one is evidence that the
connection entered through the pinned surface rather than a way to manufacture that evidence. -/
public def PinnedConn : Type := (PinnedConn.spec).ty

namespace PinnedConn

private def toImpl (p : PinnedConn) : PinnedConnImpl := (spec).toImpl p

/-- One adoption step: it reads the connection's installed route and this step's carrier identity, and either
hands the connection on or fails on the `Task.EAsync IO.Error` channel. The two observations are the identity
the route recorded and the identity the runtime gave the step; the OS thread id is neither. -/
private def adoptRepr (p : PinnedConn) : Pinned.Repr Conn :=
  Pinned.mkRepr fun _ => ⟨fun k ctx => do
    let conn := (toImpl p).conn
    match ← Conn.pinnedOwner? conn, ctx.worker? with
    | some owner, some worker =>
        if owner == worker then
          k (.ok conn) ctx
        else
          k (.error (.userError
            s!"PinnedConn.adopt: the connection's installed route belongs to carrier {owner}, and this step runs on carrier {worker}")) ctx
    | some owner, none =>
        k (.error (.userError
          s!"PinnedConn.adopt: the connection's installed route belongs to carrier {owner}, and this step has no carrier identity")) ctx
    | none, _ =>
        k (.error (.userError
          "PinnedConn.adopt: the connection has no installed delivery route")) ctx⟩

/-- **Adopt a pinned connection into the computation that runs on its carrier.** The connection's installed
delivery route supplies the owner, and the current step's `Task.Ctx.worker?` must be that same carrier; a
connection with no installed route, a step with no carrier identity, and a foreign step are each refused
loudly rather than letting the body run where every completion would take the foreign path. The check is a
`Nat` comparison against the route's recorded owner, never against an OS thread id, and the returned connection
is the same opaque token the route handed over: adoption observes and refuses, it changes no delivery state.
A refusal is a value on the `Task.EAsync IO.Error` channel, so it composes with the handler's own failure
handling. -/
public def adopt (p : PinnedConn) : Pinned Conn := Pinned.ofRepr (adoptRepr p)

end PinnedConn

end LeanIn.Runtime

end
