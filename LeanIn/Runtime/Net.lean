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
a carrier program is driven by that carrier. A connection accepted through a pinned serving route —
`Runtime.serveGroupCarriers` and the five pinned defaults — has the accepting worker's pinned enqueue installed
with `Conn.setDelivery` before the body's first step, so its raw and awaited completions are enqueued for that
carrier and resume on its owner, whichever thread delivered them. The route has two verbs: the owning carrier's
own loop callback takes the lane alone (no readiness bit, no wake), while a delivery from another thread — a
timeout on a timer thread, a sibling acceptor's abort — sets the owner's readiness bit and wakes its loop. The
`Shared`-suffixed counterparts instead spawn each connection's body on the shared inject and install no delivery
route, so an awaited completion falls through to the shared route and nothing about the connection is
owner-pinned. A pinned route requires a group listener; an ordinary `.exclusive` listener is served through the
`Shared` counterparts, and a pinned route refuses it loudly rather than running it as though it were pinned.
This file keeps the operations' names, types and meanings; what changed is what they run on.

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


/-! ## The pinned and shared boundary

The work a connection's handler starts belongs to the carrier that owns the connection, and `Pinned` is where
that is said in a type. `Pinned α` is a computation that stays on its connection's carrier; `Shared α` is one
that does not, and the two are different types, so a handler states which side it means rather than leaving it
to a comment.

Neither type is a view of the runtime's task layer. `Pinned α` and `Shared α` are structures whose only field is
an opaque representation token: no operation returns the computation behind a token, so a caller can hold one,
sequence it with the public instances, and hand it back to this file, but cannot reach the raw
`Task.EAsync`/`Task.Async` it denotes. Construction is narrow and effect-typed: `Pinned.spawn` starts pinned work
on the connection's carrier, `Pinned.withScope`/`Pinned.finally`/`Pinned.sleep` are the scope-bound operations,
the `PinnedConn` operations read, write and close the socket, and `PinnedConn.awaitLeaf` is the one explicit
registration for work that completes off the step and resumes through the connection's installed owner route.
`Pinned.detach`/`Pinned.awaitShared` are the only crossings to the shared side, and `Shared.ofEAsync` is the
explicit shared construction. The runner that reaches the raw layer, `Pinned.run`, is private to this file, and
so is the environment a pinned computation runs with.

`PinnedTask α` is a pinned computation's handle on work it started: its fields — the child's runtime handle and
the worker that owns it — are private. `Pinned.spawn` is the only public producer of one, and no operation unwraps
one.
-/

/-- The environment a pinned computation runs with: the executor worker that owns the connection it serves.
Private: ownership is a property of the connection's installed delivery route, so it is never a value a handler
supplies for itself. -/
private structure PinnedEnv where
  /-- The worker that owns this connection, as the executor indexes carriers. An index rather than an OS thread
  id: it is the identity an owner check compares, never a thread diagnostic. -/
  owner : Nat
  /-- The cancellation scope the current pinned step runs under, when one is active. The route creates the
  request scope and the fast pinned operations register their timers and cleanup with it. -/
  scope : Option Scope := none

namespace Pinned

/-- A pinned computation's representation: one step, run with its connection's environment. -/
private structure Impl (α : Type) where
  /-- The computation, given the environment of the connection it serves. -/
  run : PinnedEnv → Task.EAsync IO.Error α

/-- The operations behind a pinned computation, kept in a private spec so the public token has no eliminator
and the runtime effect behind it cannot be reached from outside this file. -/
private structure Spec (α : Type) where
  /-- The token type itself. -/
  ty : Type
  /-- Wrap an implementation in the token. -/
  ofImpl : Impl α → ty
  /-- Unwrap a token, inside this file. -/
  toImpl : ty → Impl α

private def specImpl (α : Type) : Spec α where
  ty := Impl α
  ofImpl := id
  toImpl := id

private opaque spec (α : Type) : Spec α := specImpl α

end Pinned

/-- The opaque representation of a pinned computation. It has no public constructor, operation or eliminator:
a token can be held and passed back to this file, and nothing else. -/
def Pinned.Repr (α : Type) : Type := (Pinned.spec α).ty

/-- **A computation pinned to the carrier that owns its connection.** A token rather than a record: its
representation is the private spec above, so a caller can hold one, compose it with the `Monad` and
`MonadExcept` instances, and hand it back to a route in this file. It can be constructed only through the
effect-typed operations in this file; the computation behind it cannot be read, and it cannot be pattern-matched. -/
structure Pinned (α : Type) where
  private mk ::
  /-- The opaque representation. -/
  repr : Pinned.Repr α

namespace Pinned

/-- Wrap a runtime step as a pinned computation. Private: the only way to make one. -/
private def ofRun {α : Type} (run : PinnedEnv → Task.EAsync IO.Error α) : Pinned α :=
  ⟨(Pinned.spec α).ofImpl ⟨run⟩⟩

/-- The runtime step a pinned computation denotes, given its environment. Private: this is `Pinned.run`, and it is
what a route in this file uses to start a handler. No public operation returns the effect it produces. -/
private def run {α : Type} (a : Pinned α) : PinnedEnv → Task.EAsync IO.Error α :=
  ((Pinned.spec α).toImpl a.repr).run

/-- The `pure` of pinned computations. A named definition rather than only an instance field because Lean
elaborates an instance body in the exported view, where this file's private helpers are not visible; the
instances below forward to it. -/
def ret {α : Type} (v : α) : Pinned α :=
  Pinned.ofRun fun _ => pure v

/-- The `bind` of pinned computations. The environment is threaded unchanged, so both halves run with the
connection their runner was given. -/
def bind {α β : Type} (a : Pinned α) (f : α → Pinned β) : Pinned β :=
  Pinned.ofRun fun env => do
    let v ← Pinned.run a env
    Pinned.run (f v) env

/-- The `throw` of pinned computations: a failure is the value the runtime effect carries, not a panic. -/
def fail {α : Type} (e : IO.Error) : Pinned α :=
  Pinned.ofRun fun _ => Task.EAsync.fail e

/-- The `tryCatch` of pinned computations: the handler runs in the same environment as the computation it
recovers. -/
def handle {α : Type} (a : Pinned α) (h : IO.Error → Pinned α) : Pinned α :=
  Pinned.ofRun fun env =>
    try
      Pinned.run a env
    catch e =>
      Pinned.run (h e) env

instance : Monad Pinned where
  pure v := Pinned.ret v
  bind a f := Pinned.bind a f

instance : MonadExcept IO.Error Pinned where
  throw e := Pinned.fail e
  tryCatch a h := Pinned.handle a h

end Pinned

namespace Shared

/-- A shared computation's representation: one step, run on the runtime's shared route. -/
private structure Impl (α : Type) where
  /-- The computation. -/
  run : Task.Async α

/-- The operations behind a shared computation, kept in a private spec so the public token has no eliminator
and the runtime computation behind it cannot be reached from outside this file. -/
private structure Spec (α : Type) where
  /-- The token type itself. -/
  ty : Type
  /-- Wrap an implementation in the token. -/
  ofImpl : Impl α → ty
  /-- Unwrap a token, inside this file. -/
  toImpl : ty → Impl α

private def specImpl (α : Type) : Spec α where
  ty := Impl α
  ofImpl := id
  toImpl := id

private opaque spec (α : Type) : Spec α := specImpl α

end Shared

/-- The opaque representation of a shared computation. Like `Pinned.Repr`, it has no public constructor,
operation or eliminator. -/
def Shared.Repr (α : Type) : Type := (Shared.spec α).ty

/-- **A computation on the shared route.** The other side of the boundary from `Pinned`: a computation that does
not belong to a connection's carrier. Its representation is the private spec above, so a caller can hold one and
compose it with the `Monad` instance. It can be constructed only through `Shared.ofEAsync`; the computation behind
it cannot be read. -/
structure Shared (α : Type) where
  private mk ::
  /-- The opaque representation. -/
  repr : Shared.Repr α

namespace Shared

/-- Wrap a shared runtime step. Private: the only way to make one. -/
private def ofAsync {α : Type} (a : Task.Async α) : Shared α :=
  ⟨(Shared.spec α).ofImpl ⟨a⟩⟩

/-- The runtime step a shared computation denotes. Private: no public operation returns it. -/
private def toAsync {α : Type} (a : Shared α) : Task.Async α :=
  ((Shared.spec α).toImpl a.repr).run

/-- The `pure` of shared computations. A named definition rather than only an instance field because Lean
elaborates an instance body in the exported view, where this file's private helpers are not visible; the
instance below forwards to it. -/
def ret {α : Type} (v : α) : Shared α :=
  Shared.ofAsync (pure v)

/-- The `bind` of shared computations. -/
def bind {α β : Type} (a : Shared α) (f : α → Shared β) : Shared β :=
  Shared.ofAsync do
    let v ← Shared.toAsync a
    Shared.toAsync (f v)

instance : Monad Shared where
  pure v := Shared.ret v
  bind a f := Shared.bind a f

end Shared

/-- The representation of a pinned connection: the socket its handler drives and the environment the handler
runs with. -/
private structure PinnedConnImpl where
  /-- The connection this handler drives. -/
  conn : Conn
  /-- The environment the handler runs with. -/
  env : PinnedEnv

namespace PinnedConn

/-- The operations behind a pinned connection, kept in a private spec so the public type has no public
eliminator: no `casesOn` can reach the socket or the environment behind one. -/
private structure Spec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation a constructor produced. -/
  ofImpl : PinnedConnImpl → ty
  /-- Unwrap a value for an operation inside this file. -/
  toImpl : ty → PinnedConnImpl

private def specImpl : Spec where
  ty := PinnedConnImpl
  ofImpl := id
  toImpl := id

private opaque spec : Spec := specImpl

end PinnedConn

/-- **A connection on its owning carrier.** A token rather than a pair: the socket and the environment behind it
are the private spec's, so only this file constructs one, and a handler holds it and reads the socket through
this file's operations. -/
def PinnedConn : Type := (PinnedConn.spec).ty

/-- The representation of a pinned child task: the handle on it and the worker that owns it. -/
private structure PinnedTaskImpl (α : Type) where
  /-- The child computation's runtime handle. -/
  handle : Task.Task (Except IO.Error α)
  /-- The worker that owns the child computation. -/
  owner : Nat

namespace PinnedTask

/-- The operations behind a pinned child task, kept in a private spec so the public type has no public
eliminator: no `casesOn` can reach the handle or the owner behind one. -/
private structure Spec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap the implementation a constructor produced. -/
  ofImpl : PinnedTaskImpl α → ty
  /-- Unwrap a value for an operation inside this file. -/
  toImpl : ty → PinnedTaskImpl α

private def specImpl (α : Type) : Spec α where
  ty := PinnedTaskImpl α
  ofImpl := id
  toImpl := id

private opaque spec (α : Type) : Spec α := specImpl α

end PinnedTask

/-- **A pinned computation's handle on work it started.** Its representation — the child's runtime handle and
the worker that owns it — is the private spec's, so no operation unwraps one; `Pinned.spawn` is the only producer. -/
def PinnedTask (α : Type) : Type := (PinnedTask.spec α).ty

/-- **The step's own worker identity**, read at the step that is running. A pinned operation compares it with a
connection's installed delivery owner, so a step whose worker is unknown is treated as foreign. -/
private def stepWorker? : Task.Async (Option Nat) :=
  ⟨fun k ctx => k ctx.worker? ctx⟩

namespace PinnedConn

/-- Build a pinned connection from the socket and the worker that owns it. Private: a route in this file
constructs one only after installing that worker's delivery route on the connection. -/
private def ofConn (c : Conn) (owner : Nat) : PinnedConn :=
  (PinnedConn.spec).ofImpl ⟨c, ⟨owner, none⟩⟩

/-- The socket and environment behind a pinned connection, for this file's operations. -/
private def toImpl (pc : PinnedConn) : PinnedConnImpl := (PinnedConn.spec).toImpl pc

end PinnedConn

namespace PinnedTask

/-- Build a handle on a spawned child and the worker that owns it. Private: only `Pinned.spawn` does. -/
private def ofHandle {α : Type} (h : Task.Task (Except IO.Error α)) (owner : Nat) : PinnedTask α :=
  (PinnedTask.spec α).ofImpl ⟨h, owner⟩

/-- The handle and owner behind a pinned child task, for this file's operations. -/
private def toImpl {α : Type} (t : PinnedTask α) : PinnedTaskImpl α :=
  (PinnedTask.spec α).toImpl t

end PinnedTask

namespace Pinned

/-- The failure a fast pinned effect raises when its scope was cancelled. It is a bounded internal signal, not a
caller-supplied `IO` computation: a route compares it with `Pinned.isCancelled` and reports the cancellation on
its abort channel. -/
def cancelledError : IO.Error :=
  .userError "Pinned: the step was cancelled by its scope"

/-- Whether `e` is the cancellation signal a fast pinned effect raises. -/
def isCancelled (e : IO.Error) : Bool :=
  e.toString == cancelledError.toString

/-- Refuse the step when its scope has been cancelled. This is the one read-only scope observation a fast pinned
operation needs; it exposes neither the scope's token nor its registered state. -/
private def checkScope (env : PinnedEnv) : Task.EAsync IO.Error Unit := do
  match env.scope with
  | some s => if ← monadLift (Scope.cancelled? s) then throw cancelledError
  | none => pure ()

/-- **Refuse the step when its request scope was cancelled.** A pinned computation calls this before a fast
effect; the route maps the cancellation signal to its abort channel. -/
def checkScope : Pinned Unit :=
  Pinned.ofRun fun env => checkScope env

/-- **Run `body` under a fresh cancellation scope**, created as a child of the active one when there is one.
`onScope` is the route's callback for the new scope, and `Scope.exit` runs the registered cleanup exactly once
whether the body returns or fails. -/
def withScope {α : Type} (onScope : Scope → IO Unit) (body : Pinned α) : Pinned α :=
  Pinned.ofRun fun env => do
    let sc ← match env.scope with
      | some p => Scope.child p
      | none => Scope.new
    monadLift (onScope sc)
    let inner := { env with scope := some sc }
    let outcome ← try
        let v ← Pinned.run body inner
        pure (.ok v)
      catch e => pure (.error e)
    monadLift (Scope.exit sc)
    match outcome with
    | .ok v => pure v
    | .error e => throw e

/-- **A finalizer bound to the value and the ordinary-failure channel.** The hook runs on the way out of the
body; its failure replaces the body's outcome, as `MonadFinally` specifies. -/
def finally {α : Type} (body : Pinned α) (fin : Pinned Unit) : Pinned α :=
  Pinned.ofRun fun env => do
    try
      let v ← Pinned.run body env
      Pinned.run fin env
      pure v
    catch e =>
      Pinned.run fin env
      throw e

/-- **Sleep under the active scope.** The timer is retired when the scope exits and its cancellation signal
resumes the parked step with `Pinned.cancelledError`; a normal fire resumes it with unit. No other carrier is
occupied while it waits. -/
def sleep (clock : Clock) (d : Std.Time.Millisecond.Offset) : Pinned Unit :=
  Pinned.ofRun fun env => ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Unit)))
    let cancel ← Task.Cancel.new
    let unreg ← Std.Mutex.new ((pure () : IO Unit))
    let unregister : IO Unit := do
      let retire ← unreg.atomically do get
      retire
    let fire : IO Unit := do
      unregister
      Task.Join.resolveFirst cell ctx.resume (.ok ())
    let onCancel : IO Unit := do
      unregister
      Task.Join.resolveFirst cell ctx.resume (.error cancelledError)
    let retire ← clock.scheduleCancel d cancel fire onCancel
    match env.scope with
    | some s =>
        let retireWait ← s.addWait retire
        unreg.atomically do set retireWait
        if ← Scope.cancelled? s then retire
    | none => pure ()
    (Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨cell, ctx.cancel⟩)).step
      (fun r ctx' => k (match r with | .ok () => .ok () | .error e => .error e) ctx') ctx⟩

/-- **Start a pinned computation as a child of the connection's carrier.** The child's first step is enqueued
through the spawning step's own route, which is the owner's own queue, so the child starts on that carrier; its
later steps follow the route table at the worker that fires them. The handle records the owner. A step that is
not the connection's owner is refused rather than allowed to start work on the wrong carrier. -/
def spawn {α : Type} (a : Pinned α) : Pinned (PinnedTask α) :=
  Pinned.ofRun fun env => do
    let w? ← Task.EAsync.ofAsync stepWorker?
    match w? with
    | none =>
        throw (.userError "Pinned.spawn: the step has no known worker, so the child's carrier is unknown")
    | some w =>
        if w == env.owner then
          let h ← Task.MonadAsync.spawn (Pinned.run a env)
          pure (PinnedTask.ofHandle h env.owner)
        else
          throw (.userError s!"Pinned.spawn: worker {w} is not the connection's owner {env.owner}")

/-- **Await a child this connection started.** The guard runs before any await: the step must know its worker,
and that worker must be both this connection's owner and the child's owner, or the await is refused through the
pinned error channel. Only an adopted, same-owner step reaches the raw await. -/
def await {α : Type} (t : PinnedTask α) : Pinned α :=
  Pinned.ofRun fun env => do
    let impl := PinnedTask.toImpl t
    let w? ← Task.EAsync.ofAsync stepWorker?
    match w? with
    | none =>
        throw (.userError "Pinned.await: the step has no known worker, so same-owner awaits cannot be checked")
    | some w =>
        if w == env.owner && w == impl.owner then
          Task.Async.await impl.handle
        else
          throw (.userError
            s!"Pinned.await: worker {w} is not the owner {env.owner} of the connection and its child {impl.owner}")

/-- **Cancel a child on its owner.** The cancellation is delivered as an item on the owner's own route rather
than written to owner-local state from the cancelling step; the item's action is what sets the token and settles
the handle, so it runs on the carrier the child belongs to. The same-owner guard as `Pinned.await` runs first. -/
def cancel {α : Type} (t : PinnedTask α) (e : IO.Error) : Pinned Unit :=
  Pinned.ofRun fun env => do
    let impl := PinnedTask.toImpl t
    let w? ← Task.EAsync.ofAsync stepWorker?
    match w? with
    | none =>
        throw (.userError "Pinned.cancel: the step has no known worker, so the child's carrier is unknown")
    | some w =>
        if w == env.owner && w == impl.owner then
          let push ← Task.EAsync.ofAsync Task.Async.push
          monadLift (push (Task.Item.ofAction
            (Task.Task.cancel impl.handle push (Except.error e))))
        else
          throw (.userError
            s!"Pinned.cancel: worker {w} is not the owner {env.owner} of the connection and its child {impl.owner}")

/-- **Hand a child's completion to the shared side.** The returned computation may be run by any carrier; the
child itself keeps running on its owner, and its `Except` outcome travels unchanged. -/
def detach {α : Type} (t : PinnedTask α) : Shared (Except IO.Error α) :=
  Shared.ofAsync (Task.Async.await (PinnedTask.toImpl t).handle)

/-- **Rejoin a shared computation as pinned work.** The `Except` is preserved: a shared failure becomes the
pinned step's failure. No owner check is imposed here — this is a crossing — so the continuation may be
delivered on the shared resolver's route rather than the connection's lane. -/
def awaitShared {α : Type} (s : Shared (Except IO.Error α)) : Pinned α :=
  Pinned.ofRun fun _ => Shared.toAsync s

end Pinned

namespace PinnedConn

/-- The raw socket behind a pinned connection, for this file's operations. -/
private def raw (pc : PinnedConn) : Conn := (PinnedConn.toImpl pc).conn

/-- **Refuse unless this step is the connection's owner.** The step must know its worker, and that worker must
be the owner the connection's installed delivery route names and the environment the handler runs with. Every
connection-bound operation checks this before it touches the socket, so a stray continuation cannot start a
read, a send or a close on the wrong carrier. -/
private def requireOwner (pc : PinnedConn) (env : PinnedEnv) (what : String) :
    Task.EAsync IO.Error Unit := do
  match ← monadLift (Io.Conn.pinnedOwner? (PinnedConn.raw pc)) with
  | none =>
      throw (.userError s!"{what}: the connection has no installed delivery route")
  | some installed =>
      match ← Task.EAsync.ofAsync stepWorker? with
      | none =>
          throw (.userError s!"{what}: the step has no known worker, so the connection's owner cannot be checked")
      | some w =>
          if w == installed && env.owner == installed then pure ()
          else throw (.userError s!"{what}: worker {w} is not the connection's delivery owner {installed}")

/-- Receive up to `size` bytes on the connection, pinned. `none` is end of stream, which is not a failure. -/
def recv (pc : PinnedConn) (size : UInt64 := 65536) : Pinned (Option ByteArray) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.recv"
    Io.recv (PinnedConn.raw pc) size

/-- **Receive with a deadline, pinned.** `none` when the deadline elapses first; `some result` for the read's
own outcome. The timer belongs to the caller's clock, as `Io.recvTimeoutRaw` specifies, and the read's
completion and the expiry race under that operation's first-wins guard. -/
def recvTimeout (pc : PinnedConn) (clock : Clock) (d : Std.Time.Millisecond.Offset)
    (size : UInt64 := 65536) : Pinned (Option (Option ByteArray)) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.recvTimeout"
    ⟨fun k ctx => Io.recvTimeoutRaw (PinnedConn.raw pc) clock.schedule d size
      (fun r => k (.ok r) ctx)⟩

/-- The peer's address, read-only and pinned, when the shim can report it. -/
def peerAddr (pc : PinnedConn) : Pinned (Option Std.Net.SocketAddress) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.peerAddr"
    monadLift (Io.peerAddr (PinnedConn.raw pc))

/-- Send one buffer on the connection, pinned. -/
def send (pc : PinnedConn) (data : ByteArray) : Pinned Unit :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.send"
    Io.send (PinnedConn.raw pc) data

/-- Send several buffers **as one write** on the connection, pinned. -/
def sendAll (pc : PinnedConn) (data : Array ByteArray) : Pinned Unit :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.sendAll"
    Io.sendAll (PinnedConn.raw pc) data

/-- Shut down the write side of the connection, pinned. -/
def shutdown (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.shutdown"
    Io.shutdown (PinnedConn.raw pc)

/-- Close the connection's socket, pinned. A handler usually leaves the close to the serving route, which
closes the connection when the body is done; this is for a body that closes earlier. -/
def close (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.close"
    monadLift (Io.close (PinnedConn.raw pc))

/-- The loop that accepted the connection, read-only, pinned. It is the accepting loop's own identity, copied
from the listener, and it is not a worker index. -/
def acceptedLoopId? (pc : PinnedConn) : Pinned (Option Nat) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.acceptedLoopId?"
    monadLift (Io.Conn.acceptedLoopId? (PinnedConn.raw pc))

/-- **How one leaf effect's registration continued.** The two failures a caller distinguishes are kept apart: an
ordinary raise is the application's, which a caller may answer, while a transport abort only closes the
connection. A completed effect carries its value. -/
inductive LeafResult (α : Type) where
  /-- The effect completed with a value. -/
  | value (v : α)
  /-- The effect raised an ordinary error. -/
  | error (e : IO.Error)
  /-- The effect aborted for transport reasons. -/
  | abort (e : IO.Error)

/-- **Run one callback-registered effect on the connection it belongs to.** `register` is invoked once, in this
step, with the completion callback; every completion it reports re-enters the pinned step only through the
connection's installed owner route (`Io.Conn.deliverOnOwner`), so an effect a timer or another carrier completes
still resumes on the carrier that owns the connection. The first completion wins and later ones are dropped.

Only a connection a pinned serving route admitted is accepted: the running step must be the connection's
installed delivery owner, and a connection with no route, an unknown step worker, or a different one is refused
through the pinned error channel before `register` runs. The registration receives a callback and nothing else —
no task, cell, token, context or route is exposed. -/
def awaitLeaf {α : Type} (pc : PinnedConn)
    (register : (LeafResult α → IO Unit) → IO Unit) : Pinned (LeafResult α) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc env "PinnedConn.awaitLeaf"
    let conn := PinnedConn.raw pc
    ⟨fun k ctx => do
      let done ← Std.Mutex.new false
      let resume (outcome : LeafResult α) : IO Unit := do
        let first ← done.atomically do
          let fired ← get
          if fired then return false
          else
            set true
            return true
        if first then Io.Conn.deliverOnOwner conn (fun o => k (.ok o) ctx) outcome
      register resume⟩

end PinnedConn

namespace Shared

/-- Lift a runtime computation into a shared computation. A constructor, not an eliminator — no operation
returns the computation behind a `Shared` token. -/
def ofEAsync {α : Type} (a : Task.EAsync IO.Error α) : Shared (Except IO.Error α) :=
  Shared.ofAsync a

end Shared

/-! ## The serving routes

Two shapes, one per side of the boundary. The pinned defaults take `PinnedConn → Pinned Unit` and keep each
connection's handler on the accepting loop's owner: the delivery route is installed before the body's first
step, and that first step is enqueued on the owner's lane. The `Shared`-suffixed counterparts take
`Conn → Shared (Except IO.Error Unit)` and spawn each body on the shared inject, so any carrier may take it —
the explicit way to ask for shared dispatch.

A pinned default requires a group listener (`.reuseport` or `.handoff`): its connections are the ones created
with the accepting loop as their owner. An exclusive listener's connections are not pinned, so a pinned route
refuses it loudly rather than serving it as though it were. `serveGroupCarriers` gives every carrier a listener
of its own; the per-listener routes below serve one listener and pin each connection to that listener's owner
worker.
-/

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

/-- The owner-only pinned verb for a worker: the lane alone, no readiness bit and no wake, because the owner
is the caller. -/
private def pinnedOwnerPush (e : Executor cap) (worker : Nat) : Task.Item → BaseIO Unit :=
  fun it => Sched.Executor.pushPinnedOwnerRaw e worker (Task.Item.sendable it).val

/-- The foreign pinned verb for a worker: the lane, the readiness bit and the broadcast, for a delivery that
may arrive from another thread — a timer, a sibling acceptor's abort, a synchronous refusal. -/
private def pinnedForeignPush (e : Executor cap) (worker : Nat) : Task.Item → BaseIO Unit :=
  fun it => Sched.Executor.pushPinnedRaw e worker (Task.Item.sendable it).val

/-- **Run `a` with the local route replaced for its own first step**, restoring the caller's route for the
continuation. A spawn reads `ctx.resume` to enqueue the child, so the override wraps the *spawn computation*,
not the child: wrapping the child would be too late. -/
private def withResume (resume : Task.Item → BaseIO Unit) (a : Task.Async α) : Task.Async α :=
  ⟨fun k ctx => a.step (fun v ctx' => k v { ctx' with resume := ctx.resume }) { ctx with resume := resume }⟩

/-- **Spawn onto worker `worker`'s pinned lane.** The item `Async.spawn` enqueues through the parent's local
route is placed on that worker's lane instead; the child's context is rebuilt at fire time from the unchanged
route table, so its first step names that worker. The push is owner-made because the spawning step runs on
that carrier. -/
private def spawnPinned (e : Executor cap) (worker : Nat) (a : Task.Async α) :
    Task.Async (Task.Task α) :=
  withResume (pinnedOwnerPush e worker) (Task.Async.spawn a)

/-- **The group accept loop's own continuation on the accepting worker's pinned lane.** `acceptRaw`'s `push`
is the lane, and the loop that resolves the accept runs on this worker's own thread, so the push is owner-made:
lane only, no readiness bit and no wake. A sibling acceptor's abort does not come through this registration; it
resolves the parked accept through the foreign verb (`Listener.abortAcceptForeign`). The last step re-binds the
context to that worker's own route. -/
private def acceptPinned (e : Executor cap) (worker : Nat) (l : Listener) : Task.EAsync IO.Error Conn :=
  ⟨fun k ctx => do
    Io.acceptRaw l (pinnedOwnerPush e worker) (fun r => k r (ctx.rebind worker))⟩

/-- **Run a pinned body on its connection and close the connection when the body is done.** A pinned route
does not use `Conn.serveBody`: the connection's delivery route was installed before the first step, so the
close is the only thing left to do here. -/
private def PinnedConn.serve (body : PinnedConn → Pinned Unit) (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun env => do
    let conn := (PinnedConn.toImpl pc).conn
    let failed? ← try
        Pinned.run (body pc) env
        pure (none : Option IO.Error)
      catch e => pure (some e)
    monadLift (Io.close conn)
    match failed? with
    | none   => pure ()
    | some e => throw e

/-- **Run a shared handler on its connection**, keeping the close-on-exit lifetime rule. A shared route spawns
this on the shared inject; an exclusive connection records the shared route in its first step, so a raw
completion is enqueued for a carrier rather than run on the loop thread. -/
private def serveSharedBody (body : Conn → Shared (Except IO.Error Unit)) (c : Conn) :
    Task.EAsync IO.Error Unit :=
  Conn.serveBody (fun c => Shared.toAsync (body c)) c

/-- **Validate a pinned route's listener.** A pinned route keeps each connection's handler on the accepting
loop's owner, which is the owner the group listener recorded. An exclusive listener's connections are not
pinned at all, so serving one through a pinned route would silently be shared dispatch; that is refused
loudly instead. -/
private def requirePinnedListener (e : Executor cap) (l : Listener) : Task.EAsync IO.Error Unit := do
  let route ← monadLift (Listener.routeOf l)
  if route == .exclusive then
    throw (.userError "Runtime: a pinned serving route requires a group listener; use the Shared counterpart for an exclusive listener")
  let owner := Listener.ownerWorker l
  if owner ≥ e.workerCount then
    throw (.userError s!"Runtime: the listener's owner worker {owner} exceeds the executor's {e.workerCount} workers")

/-- **Admit one accepted connection on its listener owner's carrier**: check that the connection belongs to
the listener's loop, install the owner delivery route before the body's first step, and spawn the pinned body
on that owner's lane. The recorded delivery owner, the `Ctx.worker?` the body's first step is fired with, and
the worker its continuations name are the same index. -/
private def admitPinned (e : Executor cap) (l : Listener) (mk : Nat → Conn → Pinned Unit) (c : Conn) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  let expected? ← monadLift (Listener.acceptedLoopId? l)
  let actual? ← monadLift (Conn.acceptedLoopId? c)
  unless actual? == expected? do
    throw (.userError "Runtime: the accepted connection belongs to another loop")
  let owner := Listener.ownerWorker l
  monadLift (Conn.setDelivery c owner (pinnedOwnerPush e owner) (pinnedForeignPush e owner))
  Task.EAsync.ofAsync (spawnPinned e owner (Pinned.run (mk owner c) ⟨owner, none⟩))

/-- **An accept loop of our own, pinned.** It accepts `n` connections and runs each body on the accepting
loop's owner. The delivery route is installed and the body's first step is enqueued on that owner's lane before
any handler step can start a read, a send or a timer, and every later completion is enqueued for the same
carrier. All bodies are awaited, so the driver returns with nothing held. -/
def serveNJoin (hooks : Hooks) (e : Executor cap) (l : Listener) (n : Nat)
    (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  requirePinnedListener e l
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  let mk : Nat → Conn → Pinned Unit := fun owner c => PinnedConn.serve body (PinnedConn.ofConn c owner)
  for _ in List.range n do
    let client ← Listener.accept l hooks
    let h ← admitPinned e l mk client
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- The accept-until-stop loop of the pinned `serveUntilStopped`: one attempt per iteration, with the accepted
connection's handle registered in a `Registry`, until `Executor.isStopping` — then `Registry.drain` awaits
everything still registered. -/
private partial def serveUntilStoppedLoop (hooks : Hooks) (e : Executor cap) (l : Listener)
    (clock : Clock) (interval : Std.Time.Millisecond.Offset) (mk : Nat → Conn → Pinned Unit)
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
      let h ← admitPinned e l mk client
      monadLift (Task.Registry.add reg h)
      serveUntilStoppedLoop hooks e l clock interval mk beginStop reg
    | none =>
      Task.EAsync.ofAsync (do
        sleep clock interval)
      serveUntilStoppedLoop hooks e l clock interval mk beginStop reg

/-- **Accept until the executor is stopping, pinned, then drain what is in flight.** A drain in the shape the
stop needs: stop accepting, let the connections already accepted run to completion on their owners, and return
only after awaiting them. The executor's own flag is the stop reading; the outstanding handles are a
`Registry`, and the stop is `Registry.drain`.

The trailing `hs` is the loop's initial membership, seeded once at entry before the loop runs. Each entry is a
shared computation: it is spawned on the shared inject and drained with the connections, so a caller that has
work to finish at shutdown hands it over as shared work rather than as a raw handle. -/
def serveUntilStopped (hooks : Hooks) (e : Executor cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (body : PinnedConn → Pinned Unit)
    (hs : List (Shared (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  requirePinnedListener e l
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for s in hs do
    let h ← monadLift (spawnShared e (Shared.toAsync s))
    monadLift (Task.Registry.add reg h)
  let clock := Clock.live hooks
  let noDeadline : Task.Registry (Except IO.Error Unit) → IO (IO Unit) := fun _ => pure (pure ())
  serveUntilStoppedLoop hooks e l clock interval
    (fun owner c => PinnedConn.serve body (PinnedConn.ofConn c owner)) noDeadline reg

/-- **`serveUntilStopped` with a grace deadline, pinned.** Once the executor is stopping, the loop arms a
one-shot timer for `grace`: if the drain of in-flight connections has not returned by then, `Io.stop` retires
the loop, which fails parked operations and aborts parked timers, so a handler that would sleep forever cannot
hold shutdown. The timer is disarmed when the drain returns first. -/
def serveUntilStoppedWithDeadline (hooks : Hooks) (e : Executor cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (body : PinnedConn → Pinned Unit)
    (hs : List (Shared (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  requirePinnedListener e l
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for s in hs do
    let h ← monadLift (spawnShared e (Shared.toAsync s))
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
  serveUntilStoppedLoop hooks e l clock interval
    (fun owner c => PinnedConn.serve body (PinnedConn.ofConn c owner)) beginStop reg

/-- The accept loop of the pinned `serveForever`. -/
private partial def serveForeverLoop (hooks : Hooks) (e : Executor cap) (l : Listener)
    (mk : Nat → Conn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← admitPinned e l mk c
  serveForeverLoop hooks e l mk

/-- **An accept loop that waits on the listener instead of polling it, pinned.** `Listener.accept` parks until
a connection arrives, so the loop neither sleeps between attempts nor delays an accept by a poll interval. It
has no stop condition: a parked accept is withdrawn only by retiring the loop it belongs to. Each accepted
connection is closed by its body, and no handle is awaited. -/
partial def serveForever (hooks : Hooks) (e : Executor cap) (l : Listener)
    (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  requirePinnedListener e l
  serveForeverLoop hooks e l (fun owner c => PinnedConn.serve body (PinnedConn.ofConn c owner))

/-- The admission loop of the pinned `serveBounded`: one admission per iteration, with the handles accepted so
far accumulated, until exactly `n` connections have been served — then every handle is awaited. -/
private partial def serveBoundedLoop (hooks : Hooks) (e : Executor cap) (l : Listener)
    (sem : Task.Sync.Semaphore) (mk : Nat → Conn → Pinned Unit) (i n : Nat)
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
    let h ← admitPinned e l mk client
    monadLift (Task.Registry.add reg h)
    serveBoundedLoop hooks e l sem mk (i + 1) n reg

/-- **An accept loop with an admission bound, pinned.** It serves exactly `n` connections while admitting at
most `bound` at a time: with the bound full the loop parks on the semaphore rather than admitting, and a
connection's permit is released when its body ends. The release runs on the body's own return and failure
paths; under cancellation `Item.fire` skips the whole step, so the release is skipped too — the limit
`decisions.md` D15 records. Every handle is awaited before the function returns. -/
def serveBounded (hooks : Hooks) (e : Executor cap) (l : Listener) (bound : Nat) (n : Nat)
    (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  requirePinnedListener e l
  let sem ← monadLift (Task.Sync.Semaphore.new bound)
  let managed : PinnedConn → Pinned Unit := fun pc => Pinned.ofRun fun env => do
    let push ← Task.EAsync.ofAsync Task.Async.push
    -- The body's own failure is what this reports, and the permit comes back *before* it travels, so no path
    -- out of a body can leak one.
    let failed? ← try
        Pinned.run (body pc) env
        pure none
      catch e => pure (some e)
    monadLift (Task.Sync.Semaphore.release sem push)
    match failed? with
    | none   => pure ()
    | some e => throw e
  let mk : Nat → Conn → Pinned Unit := fun owner c => PinnedConn.serve managed (PinnedConn.ofConn c owner)
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  serveBoundedLoop hooks e l sem mk 0 n reg

/-- **The shared counterpart of `serveNJoin`.** Each connection's handler runs as a `Shared` computation
spawned on the shared inject, so any carrier may take it; nothing is owner-pinned. All bodies are awaited. -/
def serveNJoinShared (hooks : Hooks) (e : Executor cap) (l : Listener) (n : Nat)
    (body : Conn → Shared (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let client ← Listener.accept l hooks
    let h ← monadLift (spawnShared e (serveSharedBody body client))
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- The accept loop of the shared `serveForever`. -/
partial def serveForeverShared (hooks : Hooks) (e : Executor cap) (l : Listener)
    (body : Conn → Shared (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← monadLift (spawnShared e (serveSharedBody body c))
  serveForeverShared hooks e l body

/-- The accept-until-stop loop of the shared `serveUntilStopped`. -/
private partial def serveUntilStoppedSharedLoop (hooks : Hooks) (e : Executor cap) (l : Listener)
    (clock : Clock) (interval : Std.Time.Millisecond.Offset)
    (body : Conn → Shared (Except IO.Error Unit))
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
      let h ← monadLift (spawnShared e (serveSharedBody body client))
      monadLift (Task.Registry.add reg h)
      serveUntilStoppedSharedLoop hooks e l clock interval body beginStop reg
    | none =>
      Task.EAsync.ofAsync (do
        sleep clock interval)
      serveUntilStoppedSharedLoop hooks e l clock interval body beginStop reg

/-- **The shared counterpart of `serveUntilStopped`**: the same drain over the executor's stop flag, with each
connection's handler spawned on the shared inject. The trailing `hs` seeds the drain with shared computations. -/
def serveUntilStoppedShared (hooks : Hooks) (e : Executor cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (body : Conn → Shared (Except IO.Error Unit))
    (hs : List (Shared (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for s in hs do
    let h ← monadLift (spawnShared e (Shared.toAsync s))
    monadLift (Task.Registry.add reg h)
  let clock := Clock.live hooks
  let noDeadline : Task.Registry (Except IO.Error Unit) → IO (IO Unit) := fun _ => pure (pure ())
  serveUntilStoppedSharedLoop hooks e l clock interval body noDeadline reg

/-- **The shared counterpart of `serveUntilStoppedWithDeadline`.** -/
def serveUntilStoppedWithDeadlineShared (hooks : Hooks) (e : Executor cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (body : Conn → Shared (Except IO.Error Unit))
    (hs : List (Shared (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for s in hs do
    let h ← monadLift (spawnShared e (Shared.toAsync s))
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
  serveUntilStoppedSharedLoop hooks e l clock interval body beginStop reg

/-- The admission loop of the shared `serveBounded`. -/
private partial def serveBoundedSharedLoop (hooks : Hooks) (e : Executor cap) (l : Listener)
    (sem : Task.Sync.Semaphore) (serve : Conn → Task.EAsync IO.Error Unit) (i n : Nat)
    (reg : Task.Registry (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  if i ≥ n then
    Task.EAsync.ofAsync (Task.Registry.drain reg)
  else
    if ← monadLift (Task.Sync.Semaphore.tryAcquire sem) then pure ()
    else Task.EAsync.ofAsync (Task.Sync.Semaphore.acquire sem)
    let client ← try
      Listener.accept l hooks
    catch e =>
      let push ← Task.EAsync.ofAsync Task.Async.push
      monadLift (Task.Sync.Semaphore.release sem push)
      throw e
    let h ← monadLift (spawnShared e (serve client))
    monadLift (Task.Registry.add reg h)
    serveBoundedSharedLoop hooks e l sem serve (i + 1) n reg

/-- **The shared counterpart of `serveBounded`**: the same admission bound and total permit release, with each
body spawned on the shared inject. -/
def serveBoundedShared (hooks : Hooks) (e : Executor cap) (l : Listener) (bound : Nat) (n : Nat)
    (body : Conn → Shared (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let sem ← monadLift (Task.Sync.Semaphore.new bound)
  let serve (c : Conn) : Task.EAsync IO.Error Unit := do
    let push ← Task.EAsync.ofAsync Task.Async.push
    let failed? ← try
        serveSharedBody body c
        pure none
      catch e => pure (some e)
    monadLift (Task.Sync.Semaphore.release sem push)
    match failed? with
    | none   => pure ()
    | some e => throw e
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  serveBoundedSharedLoop hooks e l sem serve 0 n reg

/-! ### The group route

`serveGroupCarriers` gives every carrier a listener of its own. Worker `0` binds the group's first listener on
its own loop; every other worker joins on its own loop after that single bind, so fanout happens here rather
than in `Listener.bind`. A connection belongs to the loop that accepted it. The pinned default installs that
loop's owner delivery before the body's first step, so the accept chain, the handler's first step and every
later completion stay on the accepting carrier. The `Shared` counterpart spawns each body on the shared inject
and installs no delivery route, so the connection keeps no pinned owner and its awaited completions fall through
to the shared route.
-/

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
a clean finish. The bodies it already launched stay in `reg` and are drained by the caller.

The loop's own continuation is delivered on the accepting worker's pinned lane, so it cannot be stolen off
that carrier. The `launch` closure is what places the body: the pinned route installs the connection's owner
delivery before the body's first step and enqueues that step on the same lane; the shared route spawns it on
the shared inject. -/
private partial def groupAcceptLoop (e : Executor cap) (worker : Nat) (l : Listener)
    (count? : Option Nat) (remaining : IO.Ref Nat) (group : GroupListeners)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    (reg : Task.Registry (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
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
          let h ← launch worker c
          monadLift (Task.Registry.add reg h)
        else
          monadLift (Io.close c)
        let nowDone : Bool ← match count? with
          | none => pure false
          | some _ =>
              let n ← monadLift (remaining.get : IO Nat)
              pure (n == 0)
        if nowDone then monadLift (group.abortAccepts e worker)
        groupAcceptLoop e worker l count? remaining group launch reg

/-- Serve one group listener on the carrier that bound it. The listener is closed after its acceptors stop and
its accepted bodies drain, so a per-loop shutdown releases that loop's handle while its siblings keep the port. -/
private def serveGroupListener (e : Executor cap) (worker : Nat) (l : Listener)
    (count? : Option Nat) (remaining : IO.Ref Nat) (group : GroupListeners)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  let failure? ← try
      groupAcceptLoop e worker l count? remaining group launch reg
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
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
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
        serveGroupListener e worker l count? remaining group launch
        pure ()
      catch serveError =>
        monadLift (group.abortAccepts e worker)
        throw serveError

/-- The pinned body launch for the group route: install the accepting worker's delivery route before the first
step, then enqueue that step on the same worker's lane. -/
private def groupLaunchedPinned (e : Executor cap) (body : PinnedConn → Pinned Unit)
    (worker : Nat) (c : Conn) : Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  monadLift (Conn.setDelivery c worker (pinnedOwnerPush e worker) (pinnedForeignPush e worker))
  Task.EAsync.ofAsync (spawnPinned e worker
    (Pinned.run (PinnedConn.serve body (PinnedConn.ofConn c worker)) ⟨worker⟩))

/-- The shared body launch for the group route: spawn the handler on the shared inject and install no delivery
route, so the connection keeps no pinned owner (`Conn.pinnedOwner?` stays `none`) and an awaited completion
falls through to the shared route. Nothing about this path is owner-pinned. -/
private def groupLaunchedShared (e : Executor cap) (body : Conn → Shared (Except IO.Error Unit))
    (_worker : Nat) (c : Conn) : Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  monadLift (spawnShared e (serveSharedBody body c))

/-- The group-route body common to the pinned default and its shared counterpart. -/
private def serveGroupWith (e : Executor cap) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    : IO (Carriers cap × Except IO.Error Unit) := do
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
      groupBootstrap e p worker addr count? forceHandoff announce launch start group remaining
    let cancel ← Task.Cancel.new
    let done : Except IO.Error Unit → Task.Ctx → IO Unit := fun r _ => do
      let last ← doneLeft.modifyGet fun n => if n <= 1 then (true, 0) else (false, n - 1)
      if last then
        let outcome ← match ← group.terminalError? with
          | some e => pure (.error e)
          | none   => pure r
        Task.Join.resolveFirst result (sharedPush e) outcome
    e.spawnInto worker (Task.Item.ofIndexed (some cancel) (fired cancel e a done))
  let program : Task.EAsync IO.Error Unit := do
    let cancel ← monadLift Task.Cancel.new
    Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨result, cancel⟩)
  let (c, outcome) ← runCarriersWait e p program
  return (c, outcome)

/-- **Serve one listener per carrier for the explicit group route, pinned by default.** Worker `0` binds the
first listener on its own loop and publishes the address; every other worker joins on its own loop after that
single bind, so fanout happens here rather than in `Listener.bind`. With `count? = some n` the acceptors share
one counter and the zero hit aborts every sibling's parked accept before each loop closes its own listener and
drains its accepted bodies. `forceHandoff` selects the single-acceptor fallback for a test or for a platform
without TCP SO_REUSEPORT; otherwise the first bind attempts an owned SO_REUSEPORT listener, and when the
platform or kernel refuses reuseport worker `0` owns the only listener and dispatches accepted sockets to the
other workers' loops. That fallback duplicates a POSIX descriptor per accepted socket, so it is not a Windows
route; Windows is unsupported (`scidonia/leanin#60`).

A connection belongs to the loop that accepted it. The accept loop's own continuation and every body's first
step are enqueued on that loop's owner-only pinned lane, named by the bootstrap's explicit worker index, and the
connection's delivery route is that same lane, installed before its body starts; so the accept chain, the first
step and every later completion stay on the accepting carrier, and `Conn.deliver` wakes that loop natively
after enqueueing. The bootstrap tasks are placed in each worker's own LIFO slot before the carriers start, so
the owner that binds a loop is fixed by placement rather than by a wake that cannot target it.

The handler is `PinnedConn → Pinned Unit`, so a handler failure must travel as the pinned effect's error. A raw
`IO` exception escaping a handler, and calling `serveGroupCarriers` on an executor with pre-existing carriers,
are unsupported until lifecycle hardening under `scidonia/leanin#65`. -/
def serveGroupCarriers (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Carriers cap × Except IO.Error Unit) :=
  serveGroupWith e p addr count? forceHandoff announce (groupLaunchedPinned e body)

/-- **The shared counterpart of `serveGroupCarriers`.** The same carrier-local accept loops and startup
protocol; each accepted connection's handler is spawned on the shared inject instead of being pinned to the
accepting worker. -/
def serveGroupCarriersShared (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Shared (Except IO.Error Unit)) : IO (Carriers cap × Except IO.Error Unit) :=
  serveGroupWith e p addr count? forceHandoff announce (groupLaunchedShared e body)

/-- **The loopback address a scenario binds**: `127.0.0.1` and a port. -/
def loopback (port : UInt16 := 0) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

end LeanIn.Runtime

end
