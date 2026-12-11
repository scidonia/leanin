module

public import Std
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.Time
public import LeanIn.Runtime.Scope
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

**One connection name.** `Conn` is the connection: what an accept loop hands to a per-connection body, and what
`Runtime.Io.connect` returns.

**A connection's lifetime is its body's.** The accept loops run every body through `Conn.serveBody`, which closes the
connection when the body is done with it — on its return and on its failure. The socket has to go either way: the
peer's read ends at the FIN, and the shim's slot comes back, which is what the service's own obligations count an
admitted connection by. The shim holds the handle, so whoever handed the connection over says so.

**The accept loop is still ours, and that is W10's finding, not W9's convenience.** `Std.Http.Server` cannot give
us one: its own loop runs as a stock `Task` (`Server.lean:193`), which puts the accept and every connection's
placement on the stock pool. So the loop lives here, over a listener whose accepts come back as our computations.

**Every operation returns a failure rather than raising it.** This is the first place `EAsync` is the right
answer rather than a convenience: a client that closes a connection mid-request, or a socket that reports
ECONNRESET, is the *normal* case for a server, so the error travels with the value. A panic here would take the
process down for an event a server meets every day.

**What the leaf registry no longer sees.** `Runtime.Hooks` counts registrations on `Std.Async` leaves. A server
operation on this path registers no leaf — it parks on a cell the libuv loop resolves — so `Runtime.pending`
does not count a parked read or write any more. The `hooks` parameter below is carried because the accept loops
pass it and their signatures are theirs; no socket operation here reads it.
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

/-! ## The pinned boundary

A pinned computation belongs to the carrier that owns its connection. Its representation is one runtime step
plus the connection's environment, and it is file-private: a consumer holds a `Pinned` token, composes it with
`Monad`/`MonadExcept`, and hands it back to a route in this file. The only way across to the shared side is the
typed crossing below, and the only way to run arbitrary IO on the owner is `PinnedConn.awaitLeaf`, which
settles the completion through the connection owner's close registration so it resumes on that owner's carrier.
-/

/-- The error an owner-side waiter reports when the connection owner's executor closed before the awaited work
settled. It is the public result of a `Pinned.await` whose child never completed, of a `Pinned.sleep` whose
timer never fired, and of a `PinnedConn.awaitLeaf` whose effect never completed. -/
private def closedError : IO.Error :=
  .userError "Pinned: the connection owner's executor closed before the awaited work settled"

/-- The environment a pinned computation runs with: the executor identity and the worker that own the connection
it serves. Private: ownership is a property of the connection's installed delivery route, so it is never a value a
handler supplies for itself. -/
private structure PinnedEnv where
  /-- The worker that owns this connection, as the executor indexes carriers. An index rather than an OS thread
  id: it is the identity an owner check compares, never a thread diagnostic. -/
  owner : Nat
  /-- The stable identity of the executor that owns this connection. Carried so the cleanup context this
  environment builds names the same executor as the runtime context it was derived from, rather than only the
  same worker index — another executor's worker `0` is a different owner. -/
  executorToken : Sched.Executor.OwnerToken
  /-- The owner's foreign-safe lane enqueue, callable off-owner. It sets readiness and broadcasts to a parked
  owner, and it delivers the completion of a `Pinned.awaitShared` crossing, whose resolver may be on another
  executor with the same worker number. -/
  cleanupPush : Task.Item → BaseIO Unit := fun _ => pure ()
  /-- The owner-only enqueue used by computations already executing on the owner carrier; finalizer continuations
  use it when re-enqueueing after they park. -/
  ownerPush : Task.Item → BaseIO Unit := fun _ => pure ()
  /-- The same foreign-safe lane enqueue as `cleanupPush`, reporting the executor's admission decision. The one
  producer whose public result must match the delivery it asks for is `Pinned.cancelShared`: a request the target
  owner's executor refused was not enqueued, so the answer cannot be the `.ok ()` that means admitted. No
  default: a route that stores the outcome must be given the verb that reports it. -/
  admissionPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Whether the recorded owner's route is still available, read before a request from another carrier is
  enqueued. A stopped executor keeps its lane values, but no carrier will take an item from them, so a request
  that would land there answers an error instead of leaving a request nothing can settle. No default: a route
  is only live when the construction site says how that is read. -/
  routeLive : IO Bool
  /-- Register a settlement item for this connection owner's pinned lane, answering the number that removes it or
  `none` once the owner's executor has taken its stop registrations. -/
  onStopItem : Task.Item → BaseIO (Option Nat)
  /-- Retire a stop registration and place the waiter's own settlement on the owner's lane in one committed
  transition (`Executor.commitStopItem`). Refused once the close has published: the stop section has taken the
  registration and places the closed settlement itself, so the caller queues nothing. -/
  commitStop : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Retire one registration whose settlement will never be delivered — a sleep cancelled before its timer
  armed never parks, so its pre-registered closed item must not wait for the close. -/
  cancelStop : Nat → IO Unit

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
effect-typed operations in this file; the computation behind it cannot be read, and it cannot be
pattern-matched. -/
structure Pinned (α : Type) where
  private mk ::
  /-- The opaque representation. -/
  repr : Pinned.Repr α

namespace Pinned

/-- Wrap a runtime step as a pinned computation. Private: the only way to make one. -/
private def ofRun {α : Type} (run : PinnedEnv → Task.EAsync IO.Error α) : Pinned α :=
  ⟨(Pinned.spec α).ofImpl ⟨run⟩⟩

/-- The runtime step a pinned computation denotes, given its environment. Private: this is `Pinned.run`, and it
is what a route in this file uses to start a handler. No public operation returns the effect it produces. -/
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

/-- The failure a fast pinned effect raises when its timer was retired without firing. It is a bounded internal
signal, not a caller-supplied `IO` computation. -/
def cancelledError : IO.Error :=
  .userError "Pinned: the step was cancelled by its scope"

/-- Whether `e` is the cancellation signal a fast pinned effect raises. -/
def isCancelled (e : IO.Error) : Bool :=
  e.toString == cancelledError.toString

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

/-- The representation of a pinned child task: its handle and executor/worker owner identity, plus the captured
route used for another carrier's cancellation request. -/
private structure PinnedTaskImpl (α : Type) where
  /-- The child computation's runtime handle. -/
  handle : Task.Task (Except IO.Error α)
  /-- The worker that owns the child computation. -/
  owner : Nat
  /-- The identity of the executor that owns the child. A worker index is only meaningful within this executor. -/
  executorToken : Sched.Executor.OwnerToken
  /-- The captured owner's foreign-safe pinned-lane enqueue, reporting the executor's admission decision. A
  request from another carrier is delivered here rather than through the requesting step's own route, whose
  worker index names a carrier of the requesting executor rather than of the owner's; the reported refusal is
  what keeps `Pinned.cancelShared` from answering `.ok ()` for a request that was not enqueued. -/
  foreignPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Whether the captured owner's route is still available. -/
  routeLive : IO Bool

namespace PinnedTask

/-- The operations behind a pinned child task, kept in a private spec so the public type has no public
eliminator: no `casesOn` can reach the handle or the owner behind one. -/
private structure Spec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap an implementation a constructor produced. -/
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
the executor/worker identity that owns it — is the private spec's, so no operation unwraps one; `Pinned.spawn` is
the only producer. -/
def PinnedTask (α : Type) : Type := (PinnedTask.spec α).ty

/-- **The step's own worker identity**, read at the step that is running. A pinned operation compares it with a
connection's owner, so a step whose worker is unknown is treated as foreign. -/
private def stepWorker? : Task.Async (Option Nat) :=
  ⟨fun k ctx => k ctx.worker? ctx⟩

namespace PinnedConn

/-- Build a pinned connection from the socket, the executor identity and the worker that owns it. Private: a route
in this file constructs one only after installing that worker's delivery route on the connection. -/
private def ofConn (c : Conn) (owner : Nat) (executorToken : Sched.Executor.OwnerToken)
    (cleanupPush ownerPush : Task.Item → BaseIO Unit)
    (admissionPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission) (routeLive : IO Bool)
    (cancelStop : Nat → IO Unit) : PinnedConn :=
  (PinnedConn.spec).ofImpl

/-- The socket and environment behind a pinned connection, for this file's operations. -/
private def toImpl (pc : PinnedConn) : PinnedConnImpl := (PinnedConn.spec).toImpl pc

end PinnedConn

namespace PinnedTask

/-- Build a handle on a spawned child, its owner executor and worker, and that owner's captured foreign route.
Private: only `Pinned.spawn` does. -/
private def ofHandle {α : Type} (h : Task.Task (Except IO.Error α)) (owner : Nat)
    (executorToken : Sched.Executor.OwnerToken)
    (foreignPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission) (routeLive : IO Bool) :
    PinnedTask α :=
  (PinnedTask.spec α).ofImpl ⟨h, owner, executorToken, foreignPush, routeLive⟩

/-- The handle and owner behind a pinned child task, for this file's operations. -/
private def toImpl {α : Type} (t : PinnedTask α) : PinnedTaskImpl α :=
  (PinnedTask.spec α).toImpl t

/-- Await this pinned child's stable terminal cleanup result, separately from the child task's outcome. It returns
`.ok ()` when no cancellation cleanup is claimed; after a cancellation claim it waits for terminal publication
and returns the cleanup result. -/
def awaitCleanup {α : Type} (t : PinnedTask α) : Task.Async (Except IO.Error Unit) :=
  Task.Task.awaitCleanup (PinnedTask.toImpl t).handle

end PinnedTask

namespace Pinned

def «finally» {α : Type} (body : Pinned α) (fin : Pinned Unit) : Pinned α :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx => do
      let finAsync := Pinned.run fin env
      let start : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete => do
        let fresh ← Task.Cancel.new
        let cleanupCtx : Task.Ctx :=
          { cancel := fresh
            resume := env.ownerPush
            routeAt := fun _ => env.ownerPush
            resumeShared := ctx.resumeShared
            resumeSharedAdmission := ctx.resumeSharedAdmission
            ownerStop := ctx.ownerStop
            ownerWake := some fun _ => env.admissionPush
            executorToken := some env.executorToken
            worker := env.owner
            workerKnown := true
            «local» := ctx.«local» }
        let item := Task.Item.ofDeferred cleanupCtx (fun c' => do
          -- The finalizer's completion accounts the slot before it can throw the terminal publication's
          -- first failure. Once the finalizer's own outcome has been handed to it, that throw is the
          -- publication failure and must travel; only a throw from the finalizer's own step, before it
          -- produced an outcome, is accounted as that step's failure.
          let handedOff ← IO.mkRef false
          try
            finAsync.step (fun r _ => do
              handedOff.set true
              complete r) c'
          catch e =>
            if ← handedOff.get then throw e
            else complete (.error e))
        match ← env.admissionPush item with
        | .accepted => pure ()
        | .refused  =>
            -- The owner's lane is closed, so the finalizer's first step was not enqueued. The slot this start
            -- claimed must still be accounted, or the cancellation's terminal publication — which requires
            -- every claimed slot to be done — would wait forever: report the owner-unavailable failure
            -- through the finalizer's own completion.
            complete (.error (.userError "Pinned.finally: the connection owner's executor stopped accepting work before the finalizer could start"))
      let combine (r : Except IO.Error α) (cleanup : Except IO.Error Unit) : Except IO.Error α :=
        match cleanup with
        | .error e => .error e
        | .ok () =>
            match r with
            | .ok v    => .ok v
            | .error e => .error e
      match ← Task.Cancel.registerCleanup ctx.cancel start with
      | none =>
          start (fun _ => pure ())
          (Pinned.run body env).step k ctx
      | some id =>
          (Pinned.run body env).step (fun r ctx' => do
            match ← Task.Cancel.beginOrdinaryCleanup ctx'.cancel id ctx'.resume with
            | some h =>
                (Task.Async.await h).step
                  (fun cleanup ctx'' => k (combine r cleanup) ctx'') ctx'
            | none => k r ctx') ctx⟩

/-- **Sleep on the caller's clock.** The timer is armed on the caller's clock and the step parks on its own
cell, so no other carrier is occupied while it waits; a fire that wins resumes the parked step with `.ok ()`. The
fire runs on whichever thread drives the clock's timer, not as a step of this computation, so its settlement is
committed through the environment's owner-keyed close registration (`env.commitStop`): the commit retires the
registration and places the sole result item on the connection owner's pinned lane, while a refusal means the
stop section already placed the closed item. Nothing is published on the timer's thread, so the cell is written
only by the item that won that arbitration; an accepted settlement then ends every carrier loop's native park
(`Io.wakeCarrierLoops`), the wake a carrier parked in its loop's poll needs to see the lane item.

A cancelled sleep retires its timer. The step registers the timer's retirement as a cancellation observer of its
own token before it arms, so a cancellation that wins while the deadline is still queued or wheeled takes the
timer off the wheel instead of leaving it to hold its loop until the deadline. That registration is removed both
when the timer fires and when the timer is retired without firing, and an observer that runs before the arm
returns takes a no-op from the retirement slot, because the token check after the write retires the timer on the
arming thread. The timer's cancellation token is the sleep's own, so a deadline the wheel's driver has already
taken as due is decided by the same token the step observes: the cell takes one of fire and onCancel. -/
def sleep (clock : Clock) (d : Std.Time.Millisecond.Offset) : Pinned Unit :=
  Pinned.ofRun fun env => ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error Unit)))
    -- The one-shot close settlement is registered before the timer is armed and before the step can park: the
    -- stop section places the closed item on the owner's lane, where it publishes the closed error and enqueues
    -- the parked awaiter on that worker's own queue. A refused registration means the close already took its
    -- registrations, so this sleep settles closed on its own carrier instead of arming a timer nothing can
    -- settle.
    let closedItem : Task.Item :=
      Task.Item.ofIndexed none (fun i => do
        let _ ← Task.Join.resolveFirst? cell (ctx.routeAt i) (.error closedError)
        pure ())
    let some stopId ← env.onStopItem closedItem | k (.error closedError) ctx
    -- The fire and the retirement run on whichever thread armed or retired the timer, not necessarily the
    -- connection's carrier. A settlement commits its result item through the close registration: the commit
    -- retires the registration and queues the item on the owner's lane, while a refusal means the stop section
    -- already placed the closed item. Nothing is published here, so the cell is written only by the item that
    -- won the arbitration.
    let settle (o : Except IO.Error Unit) : IO Unit := do
      let item : Task.Item :=
        Task.Item.ofIndexed none (fun i => do
          let _ ← Task.Join.resolveFirst? cell (ctx.routeAt i) o
          pure ())
      match ← env.commitStop stopId item with
      | .accepted => Io.wakeCarrierLoops
      | .refused  => pure ()
    let fire : IO Unit := settle (.ok ())
    let onCancel : IO Unit := settle (.error cancelledError)
    -- The timer's retirement, written once the arm returns and taken by whichever route applies it, so the
    -- clock's action runs at most once even though the observer and the arming thread can both reach it. A
    -- cancellation observer that takes it before the write gets the no-op, and the token check after the write
    -- retires the timer on this thread instead.
    let retireRef ← Std.Mutex.new ((Pure.pure () : IO Unit))
    let retireNow : IO Unit := do
      let retire ← retireRef.atomically do
        let retire ← get
        set ((Pure.pure () : IO Unit))
        return retire
      retire
    match ← watchCancel ctx.cancel retireNow with
    | none =>
        -- The cancellation claimed the sleep before its timer existed, so nothing will arm or park. Retire the
        -- pre-registered close settlement as well: it must not outlive the sleep that can no longer use it.
        env.cancelStop stopId
        pure ()
    | some registration =>
        let unwatch : IO Unit := unwatchCancel ctx.cancel registration
        let retire ←
          try
            -- Whichever continuation the wheel selects for this timer, the registration must not outlive it.
            clock.scheduleCancel d ctx.cancel (do unwatch; fire) (do unwatch; onCancel)
          catch e =>
            -- The arm refused before it queued anything (a loop a harness clock drives), so the observer has
            -- no timer to retire and must not outlive the failed arm. The step never parks, so its
            -- pre-registered close settlement is retired before the failure is rethrown.
            unwatch
            env.cancelStop stopId
            throw e
        retireRef.atomically do set retire
        -- A cancellation that drained the observer before the slot was written retired nothing, so it is
        -- applied here, on the thread that armed the timer; a retirement the observer already took is the
        -- no-op by then, so this cannot retire the same timer twice.
        if ← Task.Cancel.isSet ctx.cancel then retireNow
        (Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨cell, ctx.cancel⟩)).step
          (fun r ctx' => k r ctx') ctx⟩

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
          pure (PinnedTask.ofHandle h env.owner env.executorToken env.admissionPush env.routeLive)
        else
          throw (.userError s!"Pinned.spawn: worker {w} is not the connection's owner {env.owner}")

/-- **Await a child this connection started.** The guard runs before any await: the step must know its worker,
must be on the child's executor, and that worker must be both this connection's owner and the child's owner, or
the await is refused through the pinned error channel. A same-number caller from another executor is not
ownership. Only an admitted, same-owner step reaches the raw await. A pending child's result commits through
the connection owner's close registration, so it reaches that owner's carrier exactly once and the stop's
closed settlement competes with it in one transition rather than racing it. -/
def await {α : Type} (t : PinnedTask α) : Pinned α :=
  Pinned.ofRun fun env => do
    let impl := PinnedTask.toImpl t
    let w? ← Task.EAsync.ofAsync stepWorker?
    match w? with
    | none =>
        throw (.userError "Pinned.await: the step has no known worker, so same-owner awaits cannot be checked")
    | some w =>
        if Sched.Executor.OwnerToken.same env.executorToken impl.executorToken &&
            w == env.owner && w == impl.owner then
          ⟨fun k ctx => do
            match ← impl.handle.cell.value? with
            | some v => k v ctx
            | none =>
                -- The child's cell is not resolved. Two settlements exist: the child's own result and the
                -- closed error the close path holds. The registration and the child's commit are one
                -- shared-cell transition (`commitStop`): the child retires the registration and queues its
                -- result only while the close is unpublished; once the close has published, it queues nothing
                -- and the stop section queues the closed settlement itself. Exactly one item reaches the
                -- owner's carrier, and the loser queues no duplicate.
                let resultItem (r : Except IO.Error α) : Task.Item :=
                  Task.Item.ofDeferred ctx fun ctx'' => k r ctx''
                let closedItem : Task.Item :=
                  Task.Item.ofDeferred ctx fun ctx'' => k (.error closedError) ctx''
                match ← env.onStopItem closedItem with
                | some id =>
                    Task.Join.onReady impl.handle.cell ctx fun r _ => do
                      match ← env.commitStop id (resultItem r) with
                      | .accepted => pure ()
                      | .refused  => pure ()
                | none =>
                    -- The close already took its registrations, so the child's commit would be refused too.
                    -- Settle the await closed as the pinned effect's value on this carrier: the error travels
                    -- through the step's own continuation, where an enclosing `Pinned.handle` recovers it,
                    -- rather than as a thrown IO exception that would end the carrier before its final drain.
                    k (.error closedError) ctx⟩
        else
          throw (.userError
            s!"Pinned.await: worker {w} is not the owner {env.owner} of the connection and its child \
              {impl.owner}, or this step is on a different executor")

/-- **Cancel a child on its owner.** The current step must match both the connection/child owner worker and the
executor that owns the child; equal worker numbers from different executors are not ownership. The cancellation
is enqueued on the owner's route rather than written to owner-local state from the cancelling step; the item's
action runs on the child's carrier and begins cancellation. Enqueuing is not settlement: if this request wins,
the handle's cell is resolved with `e` only after registered cleanup reaches terminal; a losing request does not
replace the winner's result. The step that enqueues the item returns first. -/
def cancel {α : Type} (t : PinnedTask α) (e : IO.Error) : Pinned Unit :=
  Pinned.ofRun fun env => do
    let impl := PinnedTask.toImpl t
    let w? ← Task.EAsync.ofAsync stepWorker?
    match w? with
    | none =>
        throw (.userError "Pinned.cancel: the step has no known worker, so the child's carrier is unknown")
    | some w =>
        if Sched.Executor.OwnerToken.same env.executorToken impl.executorToken &&
            w == env.owner && w == impl.owner then
          let push ← Task.EAsync.ofAsync Task.Async.push
          let settle ← Task.EAsync.ofAsync Task.Async.resumeShared
          monadLift (push (Task.Item.ofAction
            (Task.Task.cancel impl.handle settle (Except.error e))))
        else
          throw (.userError
            s!"Pinned.cancel: worker {w} is not the owner {env.owner} of the connection and its child \
              {impl.owner}, or this step is on a different executor")

/-- **Request cancellation of a pinned task through its owner route.** A pending target's request is enqueued on
the captured target-owner lane, including when the requester is on another executor; the caller does not write
owner-local state. For that request, `.ok ()` means admitted/enqueued, not settled. With a live route, a
completed or already cancelling target returns `.ok ()` without another enqueue; an unavailable owner route
returns `.error` even if the target is already terminal, and so does a route whose executor refuses the enqueue
because its close raced the `routeLive` read: `.ok ()` is only answered for a request whose item the lane took.
The cross-executor public guarantee covers a detached requester and one target-owner `Pinned.await` waiter; it
does not establish behavior for multiple or arbitrary concurrent owner-side waiters. The same-executor non-owner
route remains available. -/
def cancelShared {α : Type} (t : PinnedTask α) (e : IO.Error) : Shared (Except IO.Error Unit) :=
  Shared.ofAsync ⟨fun k ctx => do
    let impl := PinnedTask.toImpl t
    if ← impl.routeLive then
      if ← impl.handle.token.isSet then
        k (.ok ()) ctx
      else
        match ← impl.handle.cell.value? with
        | some _ => k (.ok ()) ctx
        | none =>
            match ← impl.foreignPush
                (Task.Item.ofAction (Task.Task.cancel impl.handle ctx.resumeShared (Except.error e))) with
            | .accepted => k (.ok ()) ctx
            | .refused  =>
                k (.error (.userError
                  "Pinned.cancelShared: the target owner's executor stopped accepting pinned work before the \
                   request")) ctx
    else
      k (.error (.userError "Pinned.cancelShared: the target owner's route is no longer available")) ctx⟩

/-- **Hand a child's completion to the shared side.** The returned computation may be run by any carrier; the
child itself keeps running on its owner, and its `Except` outcome travels unchanged. -/
def detach {α : Type} (t : PinnedTask α) : Shared (Except IO.Error α) :=
  Shared.ofAsync (Task.Async.await (PinnedTask.toImpl t).handle)

/-- **Rejoin a shared computation as pinned work.** The `Except` is preserved: a shared failure becomes the
pinned step's failure, and the shared computation itself still runs wherever it runs. No owner check is imposed
here — this is a crossing — but the continuation is handed to the connection owner's pinned lane through the
connection's foreign-safe enqueue, carrying this step's token and ambient context, so the rest of the pinned
computation resumes on the connection's carrier and a cancelled waiter's continuation is skipped before it
runs. -/
def awaitShared {α : Type} (s : Shared (Except IO.Error α)) : Pinned α :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx =>
      (Shared.toAsync s).step
        (fun r _ => env.cleanupPush (Task.Item.ofDeferred ctx fun ctx'' => k r ctx'')) ctx⟩

end Pinned

namespace PinnedConn

/-- The raw socket behind a pinned connection, for this file's operations. -/
private def raw (pc : PinnedConn) : Conn := (PinnedConn.toImpl pc).conn

/-- The environment the handler runs with, which names the connection's owner. -/
private def envOf (pc : PinnedConn) : PinnedEnv := (PinnedConn.toImpl pc).env

/-- **Refuse unless this step is the connection's owner.** The step must know its worker, and that worker must
be the owner the connection's serving route named. Every connection-bound operation checks this before it
touches the socket, so a stray continuation cannot start a read, a send or a close on the wrong carrier. -/
private def requireOwner (pc : PinnedConn) (what : String) : Task.EAsync IO.Error Unit := do
  match ← Task.EAsync.ofAsync stepWorker? with
  | none =>
      throw (.userError s!"{what}: the step has no known worker, so the connection's owner cannot be checked")
  | some w =>
      if w == (PinnedConn.envOf pc).owner then pure ()
      else throw (.userError s!"{what}: worker {w} is not the connection's owner {(PinnedConn.envOf pc).owner}")

/-- Receive up to `size` bytes on the connection, pinned. `none` is end of stream, which is not a failure. -/
def recv (pc : PinnedConn) (size : UInt64 := 65536) : Pinned (Option ByteArray) :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.recv"
    Io.recv (PinnedConn.raw pc) size

/-- **Receive with a deadline, pinned.** `none` when the deadline elapses first; `some result` for the read's
own outcome. The timer belongs to the caller's clock, as `Io.recvTimeoutRaw` specifies, and the read's
completion and the expiry race under that operation's first-wins guard. -/
def recvTimeout (pc : PinnedConn) (clock : Clock) (d : Std.Time.Millisecond.Offset)
    (size : UInt64 := 65536) : Pinned (Option (Option ByteArray)) :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.recvTimeout"
    ⟨fun k ctx => Io.recvTimeoutRaw (PinnedConn.raw pc) clock.schedule d size
      (fun r => k (match r with
        | none => .ok none
        | some (.ok data) => .ok (some data)
        | some (.error e) => .error e) ctx)⟩

/-- The peer's address, read-only and pinned, when the shim can report it. -/
def peerAddr (pc : PinnedConn) : Pinned (Option Std.Net.SocketAddress) :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.peerAddr"
    monadLift (LeanIn.Runtime.peerAddr (PinnedConn.raw pc))

/-- Send one buffer on the connection, pinned. -/
def send (pc : PinnedConn) (data : ByteArray) : Pinned Unit :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.send"
    Io.send (PinnedConn.raw pc) data

/-- Send several buffers **as one write** on the connection, pinned. -/
def sendAll (pc : PinnedConn) (data : Array ByteArray) : Pinned Unit :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.sendAll"
    Io.sendAll (PinnedConn.raw pc) data

/-- Shut down the write side of the connection, pinned. -/
def shutdown (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.shutdown"
    Io.shutdown (PinnedConn.raw pc)

/-- Close the connection's socket, pinned. A handler usually leaves the close to the serving route, which
closes the connection when the body is done; this is for a body that closes earlier. -/
def close (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.close"
    monadLift (Io.close (PinnedConn.raw pc))

/-- The loop that accepted the connection, read-only, pinned. It is the accepting loop's own identity, copied
from the listener, and it is not a worker index. -/
def acceptedLoopId? (pc : PinnedConn) : Pinned (Option Nat) :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.acceptedLoopId?"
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
step, with the completion callback. The step registers its closed settlement with the connection owner's
close capability before `register` runs, and every completion it reports commits its result item through the
same capability: the registration is retired and the item placed on the owner's pinned lane in one transition
while the close is open, and a refused commit means the stop section has already placed the closed item. A
completion that wins the registration publishes its outcome before it commits, so a stop that takes the
registration in that race still settles the step with the effect's own outcome rather than the closed error.
Either way exactly one item settles the step, on the carrier that owns the connection, so an effect a timer or
another carrier completes still resumes there. A completion whose registration was refused because the close had
already published is delivered in place instead: no lane route outlives the close, and dropping it would strand
the step. The first completion wins and later ones are dropped.

Only a connection a pinned serving route admitted is accepted: the running step must be the connection's
owner, and an unknown or different step worker is refused through the pinned error channel before `register`
runs. The registration receives a callback and nothing else — no task, cell, token, context or route is
exposed. -/
def awaitLeaf {α : Type} (pc : PinnedConn)
    (register : (LeafResult α → IO Unit) → IO Unit) : Pinned (LeafResult α) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.awaitLeaf"
    ⟨fun k ctx => do
      let done ← Std.Mutex.new false
      let produced ← Std.Mutex.new (none : Option (LeafResult α))
      let firstOnly (deliver : IO Unit) : IO Unit := do
        let first ← done.atomically do
          let fired ← get
          if fired then return false
          else
            set true
            return true
        if first then deliver
      -- A stop that takes the registration while the effect is completing would otherwise deliver the closed
      -- error for an effect whose outcome is already in hand. The first completion publishes its outcome here
      -- before it commits, and the stop's closed item delivers that outcome when it finds one.
      let closedItem : Task.Item :=
        Task.Item.ofDeferred ctx fun ctx' => do
          match ← produced.atomically do pure (← get) with
          | some outcome => k (.ok outcome) ctx'
          | none         => k (.error closedError) ctx'
      match ← env.onStopItem closedItem with
      | some stopId =>
          let resume (outcome : LeafResult α) : IO Unit :=
            firstOnly do
              produced.atomically do set (some outcome)
              let item : Task.Item := Task.Item.ofDeferred ctx fun ctx' => k (.ok outcome) ctx'
              match ← env.commitStop stopId item with
              | .accepted => Io.wakeCarrierLoops
              | .refused  => pure ()
          -- A registration that throws before it produces an outcome leaves the stop hook behind otherwise;
          -- retire it so the stop places no settlement for a step that has already failed.
          try
            register resume
          catch e =>
            env.cancelStop stopId
            throw e
      | none =>
          -- The close already took its registrations, so no stop settlement can be installed and no lane
          -- route outlives it. The effect still runs on the owner's carrier, so its completion is delivered
          -- in place rather than dropped.
          register fun outcome => firstOnly (k (.ok outcome) ctx)⟩

end PinnedConn

namespace Shared

/-- Lift a runtime computation into a shared computation. A constructor, not an eliminator — no operation
returns the computation behind a `Shared` token. -/
def ofEAsync {α : Type} (a : Task.EAsync IO.Error α) : Shared (Except IO.Error α) :=
  Shared.ofAsync a

end Shared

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

/-- The accept-until-stop loop of `serveUntilStopped` and `serveUntilStoppedWithClock`: one attempt per
iteration, with the accepted connection's handle registered in a `Registry`, until `Executor.isStopping` — then
`Registry.drain` awaits everything still registered, so the stop is a drain *operation* rather than a `List.forM`
in the loop. Every interval sleep is awaited on the caller's `clock`: the live one from `serveUntilStopped`, the
supplied one from the `WithClock` entries. -/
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

/-- **`serveUntilStopped` on the caller's clock.** The same accept loop and drain, with the poll interval
awaited on `clock`; nothing on this path selects the live clock, so a driver holding a harness clock decides the
instant the next attempt runs. The production entry `serveUntilStopped` passes `Clock.live hooks` instead. -/
def serveUntilStoppedWithClock (hooks : Hooks) (clock : Clock) (e : Sched.Executor Task.Item cap)
    (l : Listener) (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  monadLift (hs.forM (fun h => Task.Registry.add reg h))
  let noDeadline : Task.Registry (Except IO.Error Unit) → IO (IO Unit) := fun _ => pure (pure ())
  serveUntilStoppedLoop hooks e l clock interval body noDeadline reg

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
interval is awaited on this entry point's clock: `serveUntilStopped` builds `Clock.live hooks`, and
`serveUntilStoppedWithClock` awaits the caller's clock instead, so a harness-driven driver can decide the instant
the next attempt runs. -/
def serveUntilStopped (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit :=
  serveUntilStoppedWithClock hooks (Clock.live hooks) e l interval body hs

/-- **`serveUntilStoppedWithDeadline` on the caller's clock.** Both runtime-managed instants are `clock`: each
poll interval is awaited on it, and the grace timer is armed with `clock.schedule`. Nothing on this path selects
the live clock, so a driver holding a harness clock decides when the next attempt runs and when the drain
deadline expires. The production entry passes `Clock.live hooks` instead. -/
def serveUntilStoppedWithDeadlineWithClock (hooks : Hooks) (clock : Clock)
    (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  monadLift (hs.forM (fun h => Task.Registry.add reg h))
  let beginStop (reg : Task.Registry (Except IO.Error Unit)) : IO (IO Unit) := do
    -- Capture the membership here, before the caller's `Registry.drain` takes and clears it: the grace
    -- callback runs after the drain has started, so re-reading `reg.state` at that point would cancel
    -- nothing. The snapshot is what the deadline cancels.
    let inFlight ← reg.state.atomically (do return (← get))
    let cancel ← Task.Cancel.new
    let atDeadline : IO Unit := do
      -- The deadline's job is to end the drain, not to promise a delivery: a shared push the closed
      -- admission refuses means the executor is stopping already, and the loop abort below must still run.
      -- The typed answer is therefore discarded at this best-effort cancellation seam.
      for h in inFlight do
        LeanIn.Task.Task.cancel h (fun it => do let _ ← e.pushInjectRaw it)
          (.error (.userError "the drain deadline expired"))
      Io.abortAll
    clock.schedule grace cancel atDeadline
    return (Task.Cancel.set cancel : IO Unit)
  serveUntilStoppedLoop hooks e l clock interval body beginStop reg

/-- **`serveUntilStopped` with a grace deadline.** Once the executor is stopping, the loop arms a
one-shot timer for `grace`: if the drain of in-flight connections has not returned by then, `Io.stop`
retires the loop, which fails parked operations and aborts parked timers, so a handler that would sleep
forever cannot hold shutdown. The timer is disarmed when the drain returns first, so a completed drain
is not followed by an unrelated loop stop.

Both instants this entry manages are one clock: `serveUntilStoppedWithDeadline` uses `Clock.live hooks` for the
poll interval and the grace timer, and `serveUntilStoppedWithDeadlineWithClock` uses the caller's clock for both. -/
def serveUntilStoppedWithDeadline (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit :=
  serveUntilStoppedWithDeadlineWithClock hooks (Clock.live hooks) e l interval grace body hs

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

/-! ## The multi-carrier group route

`serveGroupCarriers` gives every carrier a listener of its own. Worker `0` binds the group's first listener on
its own loop; every other worker joins on its own loop after that single bind, so fanout happens here rather
than in `Listener.bind`. A connection belongs to the loop that accepted it. The pinned default installs that
loop's owner delivery before the body's first step, so the accept chain, the handler's first step and every
later completion stay on the accepting carrier. `serveGroupCarriersShared` is the explicit shared counterpart:
its bodies are spawned on the shared inject and install no delivery route.
-/

/-- Spawn a computation on the shared inject, so a carrier other than the spawning one may take it. The
completion also takes the shared route: the awaiter may be on another carrier (or parked on a handle), and a
local completion would strand it there. -/
def spawnShared (e : Executor cap) (a : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resumeShared v))
  e.pushInjectIO (Task.Item.sendable it)
  return ⟨cell, cancel⟩

/-- **Wait for the program a route drives on carriers it already started, then release them.** The caller does
not park on the carriers' condition variable: it polls the program's completion cell, so a `notifyOne` meant for
a worker cannot be taken by the caller. The poll also watches the carriers themselves (`Carriers.anyFinished`),
so a carrier that ends before the program completes — an exception escaping its shift — ends the wait instead of
leaving the caller polling for a completion that cannot arrive. The carriers are stopped and joined on every
exit, and a worker's own failure is raised by the join rather than reported as a clean run; a carrier that left
without a result surfaces as the existing no-result error. -/
private def waitCarriers (e : Executor cap) (c : Carriers cap) (a : Task.Async α) : IO α := do
  -- Everything after startup — allocating the completion cell, clearing the flag, building and pushing the root's
  -- item, the wait, and reading the result — is under one cleanup: any failure stops the carriers it was given and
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
    e.pushInjectIO (Task.Item.sendable it)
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
    | some v => return v
    | none => throw (.userError "runCarriersWait: no result")
  finally
    -- A stop that throws must not skip the join: joining is what awaits every carrier and surfaces a worker's
    -- failure, so it is attempted unconditionally.
    try
      c.stop
    finally
      c.join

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
  let v ← waitCarriers e c a
  return (c, v)

/-- The owner-only pinned verb for a worker: the lane alone, no readiness bit and no wake, because the owner
is the caller. -/
private def pinnedOwnerPush (e : Executor cap) (worker : Nat) : Task.Item → BaseIO Unit :=
  fun it => Sched.Executor.pushPinnedOwnerRaw e worker (Task.Item.sendable it).val

/-- The foreign pinned verb for a worker in its reporting form: the lane, the readiness bit and the broadcast,
or the executor's reported refusal once `stop` has closed admission. The producer whose public answer must match
the delivery is `Pinned.cancelShared`, so the connection's environment captures this form as `admissionPush`. -/
private def pinnedForeignAdmissionPush (e : Executor cap) (worker : Nat) :
    Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
  fun it => Sched.Executor.tryPushPinnedRaw e worker (Task.Item.sendable it).val

/-- The same foreign pinned verb in the shape the route fields carry (`Item → BaseIO Unit`), for the deliveries
that have no result channel: a timer, a deferred `await` continuation, a finalizer cleanup, a sibling acceptor's
abort. The executor decides admission (`Sched.Executor.tryPushPinnedRaw`), and this wrapper is where a refused
delivery ends: the owner's executor has closed admission, so the lane it drains takes no further item and the
delivery that would have re-entered the connection there has no owner left to run it. Nothing is appended on
that branch, so a refused delivery leaves no lane item behind. -/
private def pinnedForeignPush (e : Executor cap) (worker : Nat) : Task.Item → BaseIO Unit :=
  fun it => do
    match ← pinnedForeignAdmissionPush e worker it with
    | .accepted => pure ()
    | .refused  => pure ()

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
context to that worker's ordinary route. -/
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

/-- **Run a shared handler on its connection**, keeping the close-on-exit lifetime rule. The launch supplies the
route: `Conn.serveBody` publishes the first step's shared-route verb on an exclusive connection, so the
group-shared route's launch on the shared inject enqueues a raw completion for a carrier rather than running it on
the loop thread — the pinned group route installs its accepting worker's lane before the first step instead —
while the caller-owned route's `spawnCallerLane` places this on worker `0`'s pinned lane with `callerRootPush`,
the lane the calling driver drains, so the body and the accepted connection's completion follow it. -/
private def serveSharedBody (body : Conn → Shared (Except IO.Error Unit)) (c : Conn) :
    Task.EAsync IO.Error Unit :=
  Conn.serveBody (fun c => Shared.toAsync (body c)) c

/-- **One group listener's loop set, shared by its acceptors.** Membership is added before the startup
barrier releases, so every acceptor sees the same set when it begins; `abortAccepts` then reaches every
member. The listeners themselves stay owned by their carrier loops, so only Lean state is touched here and
each loop closes its own native handle. -/
private structure GroupListeners where
  members : Std.Mutex (List Listener)
  /-- The first failure the group observed, and never a later one. An acceptor's operational failure and a
  body's failure both land here, so the group reports that failure instead of whatever outcome a worker
  finished with. -/
  terminalError : Std.Mutex (Option IO.Error)
  /-- The first accept stop the native context refused, when one failed. Kept apart from the terminal error
  because the body still has to complete — and its connection close has to run — before the shutdown failure
  is raised. -/
  abortError : Std.Mutex (Option IO.Error)

private def GroupListeners.new : IO GroupListeners :=
  return ⟨← Std.Mutex.new ([] : List Listener), ← Std.Mutex.new (none : Option IO.Error),
    ← Std.Mutex.new (none : Option IO.Error)⟩

private def GroupListeners.add (g : GroupListeners) (l : Listener) : IO Unit :=
  g.members.atomically do modify (l :: ·)

/-- Remember a failure only when none was recorded yet: the group's first failure is its terminal result. -/
private def GroupListeners.recordTerminalError (g : GroupListeners) (e : IO.Error) : IO Unit :=
  g.terminalError.atomically do
    let current ← get
    if current.isNone then set (some e)

private def GroupListeners.terminalError? (g : GroupListeners) : IO (Option IO.Error) :=
  g.terminalError.atomically do return (← get)

/-- Remember a refused accept stop only when none was recorded yet: the first failed stop is the one the group
reports. -/
private def GroupListeners.recordAbortError (g : GroupListeners) (e : IO.Error) : IO Unit :=
  g.abortError.atomically do
    let current ← get
    if current.isNone then set (some e)

private def GroupListeners.abortError? (g : GroupListeners) : IO (Option IO.Error) :=
  g.abortError.atomically do return (← get)

/-- Stop every member's accept side. `callerWorker?` names the carrier the stop is issued from, and each
listener's parked accept is delivered through the verb of that identity: a listener this carrier owns takes its
registered owner route, and a sibling's takes that sibling lane's foreign verb, which sets the readiness bit and
broadcasts so the sibling's loop is woken. A caller that claims no carrier identity is `none`, and is treated as
foreign for every listener: the owner-only verb is safe only on the listener's own carrier.

Every member is attempted even when one stop fails, and the first such failure is recorded on the group so the
public call can raise it after its carriers have stopped and joined; a later failure never replaces it, and one
listener's failed stop never leaves its siblings accepting. -/
private def GroupListeners.abortAccepts (g : GroupListeners) (e : Executor cap)
    (callerWorker? : Option Nat) : IO Unit := do
  let ls ← g.members.atomically do pure (← get)
  for l in ls do
    try
      let owns := match callerWorker? with
        | some w => w == l.ownerWorker
        | none   => false
      if owns then
        l.abortAccept
      else
        l.abortAcceptForeign (fun it => do
          match ← Sched.Executor.tryPushPinnedRaw e l.ownerWorker (Task.Item.sendable it).val with
          | .accepted => pure ()
          | .refused =>
              -- The sibling's executor has closed admission, which is also what ends that listener's accept
              -- loop, so the abort this push would have delivered has nothing left to interrupt.
              pure ())
    catch err =>
      g.recordAbortError err

/-- Close every registered member's accept side, best effort. Used by a startup rollback and by a carrier's own
exit: a failed arming must not leave a sibling listening on a group that will never accept, and a carrier that
leaves must not leave its siblings accepting on a group it can no longer serve. Each loop's close is queued even
though the sibling also closes its own listener after the terminal result reaches it, or after its own accept is
stopped. -/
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
          group.abortAccepts e (some worker)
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
              group.abortAccepts e (some worker)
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
      group.abortAccepts e (some worker)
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
    monadLift (group.abortAccepts e (some worker))
  else
    let accepted : Except IO.Error Conn ←
      try pure (.ok (← acceptPinned e worker l))
      catch acceptError => pure (.error acceptError)
    match accepted with
    | .error acceptError =>
        -- A stopped accept is terminal for this worker, whether the stop came from finite completion, a
        -- sibling's operational failure, or a body failure that already recorded the group's terminal error.
        -- Only the worker that observes an operational error publishes it.
        let stopped ← monadLift (Io.Listener.acceptWasStopped l)
        if stopped then
          monadLift (group.abortAccepts e (some worker))
          return
        else
          monadLift (group.recordTerminalError acceptError)
          monadLift (group.abortAccepts e (some worker))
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
        if nowDone then monadLift (group.abortAccepts e (some worker))
        groupAcceptLoop e worker l count? remaining group launch reg

/-- Serve one group listener on the carrier that bound it. The listener is closed after its acceptors stop and
its accepted bodies drain, so a per-loop shutdown releases that loop's handle while its siblings keep the port.

The drain is where the bodies this listener registered are accounted for, so it is also where a body failure is
recovered as the listener's own failure: `joinAllFirstError` awaits every handle and keeps the `Except` values a
plain `joinAll` would drop, so the failure reaches the group's result instead of a clean finish. Stopping the
siblings on that failure happened earlier, where the body produced it — the accept loop above leaves only
through a stop, and a `count? = none` loop would otherwise never reach this drain at all. -/
private def serveGroupListener (e : Executor cap) (worker : Nat) (l : Listener)
    (count? : Option Nat) (remaining : IO.Ref Nat) (group : GroupListeners)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  let failure? ← try
      groupAcceptLoop e worker l count? remaining group launch reg
      match ← Task.EAsync.ofAsync (Task.Registry.joinAllFirstError reg) with
      | some bodyError => pure (some bodyError)
      | none => pure (none : Option IO.Error)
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
        monadLift (group.abortAccepts e (some worker))
        throw serveError

/-- **Report a group body's failure where the body produces it.** The group's terminal error is recorded and the
stop is issued to every sibling acceptor *before* the serving wrapper closes the failing connection, so a peer
that observes the close cannot arrive at an acceptor this failure has not stopped. That ordering is what ends a
`count? = none` group's accepting: a join after the accept loop can only report a failure the loop already left,
and with no count to exhaust the loop never leaves on its own.

A stop that the native context refuses is recorded on the group rather than raised here: the body's completion
must still deliver so the serving wrapper closes the failing connection, and the public call reports that stop
failure after its carriers have been stopped and joined. A successful stop leaves the handler's own typed error
as the body's result.

`caller?` is the carrier the stop is issued from: a listener that carrier owns takes its owner-only route, and
every other one its foreign verb. A pinned body completes on its connection's owner, so the launch names it. A
shared body may resume on any carrier, so the launch names no carrier at all and every stop takes the
foreign-safe verb: that one both enqueues and wakes the listener's loop from a thread that may not own it, so it
is correct without knowing the caller. -/
private def groupReportFailure {α : Type} (e : Executor cap) (group : GroupListeners)
    (caller? : Option Nat) (a : Task.EAsync IO.Error α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    a.step (fun r ctx' => do
      match r with
      | .error err =>
          group.recordTerminalError err
          -- Every member is stopped; a refused stop is recorded for the public call, which reports it after its
          -- carrier cleanup, while the handler's error still delivers through `k` so the wrapper closes the
          -- connection.
          group.abortAccepts e caller?
      | .ok _ => pure ()
      k r ctx') ctx⟩

/-- The pinned body launch's failure report: the body is wrapped, so the report runs on the connection's owner
before `PinnedConn.serve` closes the connection. -/
private def groupReportPinned (e : Executor cap) (group : GroupListeners) (worker : Nat)
    (body : PinnedConn → Pinned Unit) (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun env => groupReportFailure e group (some worker) (Pinned.run (body pc) env)

/-- The shared body launch's failure report: the body is wrapped, so the report runs on the completing carrier
before `Conn.serveBody` closes the connection. The completing carrier is not necessarily the accepting one, so
the stop names no caller and takes the foreign-safe verb for every listener. -/
private def groupReportShared (e : Executor cap) (group : GroupListeners)
    (body : Shared (Except IO.Error Unit)) : Shared (Except IO.Error Unit) :=
  Shared.ofAsync (groupReportFailure e group none (Shared.toAsync body))

/-- The pinned body launch for the group route: install the accepting worker's delivery route before the first
step, then enqueue that step on the same worker's lane. -/
private def groupLaunchedPinned (e : Executor cap) (body : PinnedConn → Pinned Unit) (group : GroupListeners)
    (worker : Nat) (c : Conn) : Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  let routeLive : IO Bool := do return !(← e.isStopping)
  let cap := e.ownerStop (e.workerId worker)
  monadLift (Conn.setDelivery c worker (pinnedOwnerPush e worker) (pinnedForeignPush e worker)
    (some (pinnedForeignAdmissionPush e worker))
    (some fun item => do
      match ← Sched.Executor.OwnerStop.register cap item with
      | some _ => return .accepted
      | none   => return .refused)
    (some cap))
  Task.EAsync.ofAsync (spawnPinned e worker
    (Pinned.run
      (PinnedConn.serve (groupReportPinned e group worker body)
        (PinnedConn.ofConn c worker (Sched.Executor.ownerToken e)
          (pinnedForeignPush e worker) (pinnedOwnerPush e worker)
          (pinnedForeignAdmissionPush e worker) routeLive
          (Sched.Executor.OwnerStop.register cap)
          (Sched.Executor.OwnerStop.commit cap)
          (fun id => Sched.Executor.OwnerStop.cancel cap id)))
      { owner := worker
        executorToken := Sched.Executor.ownerToken e
        cleanupPush := pinnedForeignPush e worker
        ownerPush := pinnedOwnerPush e worker
        admissionPush := pinnedForeignAdmissionPush e worker
        routeLive := routeLive
        onStopItem := Sched.Executor.OwnerStop.register cap
        commitStop := Sched.Executor.OwnerStop.commit cap
        cancelStop := fun id => Sched.Executor.OwnerStop.cancel cap id }))

/-- The shared body launch for the group route: spawn the handler on the shared inject and install no delivery
route, so the connection keeps no pinned owner and an awaited completion falls through to the shared route. -/
private def groupLaunchedShared (e : Executor cap) (body : Conn → Shared (Except IO.Error Unit))
    (group : GroupListeners) (_worker : Nat) (c : Conn) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  monadLift (spawnShared e
    (serveSharedBody (fun c' => groupReportShared e group (body c')) c))

/-- The group-route body common to the pinned default and its shared counterpart. The launch is built from the
group, so a body's failure report has the group in hand at the point the body produces its outcome. -/
private def serveGroupWith (e : Executor cap) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (mkLaunch : GroupListeners → Nat → Conn →
      Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    : IO (Carriers cap × Except IO.Error Unit) := do
  if p == 0 then throw (.userError "Runtime.serveGroupCarriers: at least one carrier is required")
  if p > e.workerCount then
    throw (.userError s!"Runtime.serveGroupCarriers: {p} carriers exceed the executor's {e.workerCount} workers")
  let start ← GroupStart.new
  let group ← GroupListeners.new
  let launch := mkLaunch group
  let remaining ← IO.mkRef (count?.getD 0)
  -- Each bootstrap's completion updates this counter on that bootstrap's own carrier, so it is a locked cell
  -- rather than an `IO.Ref`: a lost decrement would leave no completion resolving the group's result, and the
  -- caller would wait for a result that cannot arrive.
  let doneLeft ← Std.Mutex.new p
  let result ← (Task.Join.new : IO (Task.Join (Except IO.Error Unit)))
  for worker in List.range p do
    let a : Task.EAsync IO.Error Unit :=
      groupBootstrap e p worker addr count? forceHandoff announce launch start group remaining
    let cancel ← Task.Cancel.new
    let done : Except IO.Error Unit → Task.Ctx → IO Unit := fun r ctx => do
      -- The last decrement is decided under the same lock, so exactly one completion resolves the result.
      let last ← doneLeft.atomically do
        let n ← get
        if n <= 1 then
          set 0
          return true
        set (n - 1)
        return false
      if last then
        -- The first failure is terminal: a recorded acceptor or body failure outranks whichever outcome the
        -- bootstraps finished with.
        let outcome ← match ← group.terminalError? with
          | some e => pure (.error e)
          | none   => pure r
        -- The driver's waiter is parked on a carrier, not on the shared list, and a stop issued before the last
        -- bootstrap finished has closed shared admission. Delivering there would refuse the resolution and
        -- leave the driver's continuation undelivered while the carriers drain. This callback runs on the
        -- finishing carrier, so its own local route is open: that carrier takes the item as soon as this step
        -- returns, before its drain's empty take, and the result is delivered exactly once where it will run.
        Task.Join.resolveFirst result ctx.resume outcome
    e.spawnInto worker (Task.Item.ofIndexed (some cancel) (fired cancel e a done))
  let program : Task.EAsync IO.Error Unit := do
    let cancel ← monadLift Task.Cancel.new
    Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨result, cancel⟩)
  -- The carriers this route starts retire the whole listener group from their own threads as they leave, before
  -- each loop context is released. A raw exception ends a carrier's shift before any group callback runs, so this
  -- is what closes the source and every sibling listener on that path: the leaving carrier still owns its loop,
  -- and `abortAccepts` reaches each member's parked accept through that member's own lane.
  let c ← startCarriersFromOnExit e 0 p (fun worker => do
    group.abortAccepts e worker
    group.closeAll)
  -- The wait raises what a carrier's own exit reported — a raw exception ends that carrier's thread and the
  -- join raises it. The route reports that failure through the result shape it already returns, so the caller
  -- reads the same `IO.Error` from the pair's `Except` instead of from a throw.
  let outcome : Except IO.Error Unit ←
    try
      waitCarriers e c program
    catch err =>
      pure (.error err)
  -- A refused accept stop is still the call's outer failure, where the serving wrappers have already closed
  -- their connections and listeners; keep that precedence over the returned pair's outcome.
  let abortError? ← group.abortError?
  match abortError? with
  | some abortError => throw abortError
  | none => return (c, outcome)

/-- **Serve one listener per carrier for the explicit group route, pinned by default.** Worker `0` binds the
first listener on its own loop and publishes the address; every other worker joins on its own loop after that
single bind, so fanout happens here rather than in `Listener.bind`. With `count? = some n` the acceptors share
one counter. When it reaches zero, every sibling's parked accept is aborted and each loop closes its own listener.
Both group routes return the first handler's typed `IO.Error`, and the unbounded form stops accepting after that error.
Active-sibling drain is not asserted at the public boundary; the public routes make no promise about when already
accepted sibling bodies complete or are cancelled relative to route return. `forceHandoff` selects the single-acceptor
fallback for a test or a platform without TCP SO_REUSEPORT; otherwise the first bind attempts an owned SO_REUSEPORT
listener. If the platform or kernel refuses reuseport, worker 0 owns the only listener and dispatches accepted sockets
to the other workers' loops. That fallback duplicates a POSIX descriptor per accepted socket, so it is not a Windows
route; Windows is unsupported (`scidonia/leanin#60`).

A connection belongs to the loop that accepted it. The accept loop's own continuation and every body's first
step are enqueued on that loop's owner-only pinned lane, named by the bootstrap's explicit worker index, and the
connection's delivery route is that same lane, installed before its body starts; so the accept chain, the first
step and every later completion stay on the accepting carrier, and `Conn.deliver` wakes that loop natively
after enqueueing. The bootstrap tasks are placed in each worker's own LIFO slot before the carriers start, so
the owner that binds a loop is fixed by placement rather than by a wake that cannot target it.

The handler is the route's `Pinned Unit` body over a `PinnedConn`. A typed handler failure travels through the
pinned effect's error. Any failure from `waitCarriers` is returned in the existing inner `.error` instead of
being thrown by this route; this includes raw carrier exit, `c.stop` failure, and a carrier that leaves without a
result. The returned error may come from cleanup or teardown rather than the original failure. On raw carrier
exit, the route aborts accepts and closes the group's listeners before that carrier's loop is released. Direct
`runCarriersWait`, `Carriers.join`, and `c.stop` calls remain throwing; startup/preflight failures remain outer
IO exceptions. Calling `serveGroupCarriers` on an executor with pre-existing carriers remains unsupported. -/
def serveGroupCarriers (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Carriers cap × Except IO.Error Unit) :=
  serveGroupWith e p addr count? forceHandoff announce (groupLaunchedPinned e body)

/-- **The shared counterpart of `serveGroupCarriers`.** The same carrier-local accept loops and startup
protocol; each accepted connection's handler is spawned on the shared inject instead of being pinned to the
accepting worker, and no delivery route is installed. Any failure from `waitCarriers` is returned in the
existing inner `.error` instead of being thrown; this includes raw carrier exit, `c.stop` failure, and a carrier
that leaves without a result. The returned error may come from cleanup or teardown rather than the original
failure. On raw carrier exit, the group aborts accepts and closes its listeners before that carrier's loop is
released. Direct `runCarriersWait`, `Carriers.join`, and `c.stop` calls remain throwing; startup/preflight
failures remain outer IO exceptions. Serving with pre-existing carriers remains unsupported. -/
def serveGroupCarriersShared (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Shared (Except IO.Error Unit)) : IO (Carriers cap × Except IO.Error Unit) :=
  serveGroupWith e p addr count? forceHandoff announce (groupLaunchedShared e body)

/-! ## The caller-owned serve route

`serveShared` is the same serving shape as `serveGroupCarriersShared`, on a loop the caller already owns instead
of loops the route creates. It binds on that loop, accepts on it and launches each admitted handler body with
`spawnCallerLane`, on worker `0`'s pinned lane with `callerRootPush` as its shared route, so the accepted
connection's completion follows that lane too; the group-shared route keeps its independent launch on the shared
inject, while the pinned group route installs its accepting carrier's delivery before the body's first step.
The loop's lifetime, its registration and its driver are the caller's, through `Runtime.withCarrierLoop` and
`Runtime.runOn`.
-/

/-- The one close `serveShared` allows itself for the listener it bound: whether an attempt has been made. The
serving program makes the normal attempt and the post-bind rollback makes it when startup or the driver failed
before that. A close can queue part of its work and then report a failure, so the attempt is recorded before
`Listener.close` is called and is never repeated. -/
private def newServeCloseAttempt : IO (IO.Ref Bool) :=
  IO.mkRef false

/-- Attempt the listener's close unless the route already has. -/
private def closeListenerOnce (attempted : IO.Ref Bool) (l : Listener) : IO Unit := do
  let already ← attempted.modifyGet fun seen => (seen, true)
  unless already do
    Listener.close l

/-- The accept loop `serveShared` drives on the caller's loop. `count? = some n` stops after `n` admissions; the
unbounded form stops only when the accept side does, which a handler failure or an accept failure causes. A
stopped accept is a deliberate end and is not the call's failure; any other accept failure is recorded on the
group and stops accepting, so the caller learns it from the result instead of a thrown step. Each body is launched
with `spawnCallerLane` on worker `0`'s pinned lane, with the connection's published delivery route on
`callerRootPush`, through the group's shared failure report, so the first handler failure stops accepting before
`Conn.serveBody` closes that connection. -/
private partial def serveSharedAcceptLoop (e : Executor cap) (hooks : Hooks) (l : Listener)
    (count? : Option Nat) (served : Nat) (group : GroupListeners)
    (body : Conn → Shared (Except IO.Error Unit))
    (reg : Task.Registry (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let finished : Bool := match count? with
    | none => false
    | some n => served >= n
  if finished then
    pure ()
  else
    let accepted : Except IO.Error Conn ←
      try
        pure (.ok (← Listener.accept l hooks))
      catch acceptError => pure (.error acceptError)
    match accepted with
    | .error acceptError =>
        if ← monadLift (Io.Listener.acceptWasStopped l) then
          pure ()
        else
          monadLift (group.recordTerminalError acceptError)
          monadLift (group.abortAccepts e none)
    | .ok c =>
        let h ← monadLift (spawnCallerLane e
          (serveSharedBody (fun c' => groupReportShared e group (body c')) c))
        monadLift (Task.Registry.add reg h)
        serveSharedAcceptLoop e hooks l count? (served + 1) group body reg

/-- `serveShared`'s program on the caller's loop: admit connections, drain every admitted body, and close the
listener it was given through the route's single close attempt. The result carries the first failure the serving
observed — a refused accept stop first, then the group's recorded handler or accept failure, then a drained body's
own error. The close is attempted before that result is selected, so the driver's final loop pass applies it, and
its failure is captured rather than thrown: a serving failure already observed stays the result, with the close
failure appended to it, and the close failure is the result only when none was observed. -/
private def serveSharedProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (closeAttempt : IO.Ref Bool)
    (count? : Option Nat) (body : Conn → Shared (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let group ← monadLift (GroupListeners.new : IO GroupListeners)
  monadLift (group.add l)
  let reg : Task.Registry (Except IO.Error Unit) ←
    monadLift (Task.Registry.new (α := Except IO.Error Unit))
  serveSharedAcceptLoop e hooks l count? 0 group body reg
  let bodyError? ← Task.EAsync.ofAsync (Task.Registry.joinAllFirstError reg)
  let abortError? : Option IO.Error ← monadLift group.abortError?
  let terminalError? : Option IO.Error ← monadLift group.terminalError?
  -- A close can queue part of its work and then fail; capturing the failure keeps it from ending the computation
  -- before the serving result it must not replace has been selected.
  let closeFailure? : Option IO.Error ←
    monadLift (show IO (Option IO.Error) from
      try
        closeListenerOnce closeAttempt l
        pure none
      catch closeError => pure (some closeError))
  let servingError? : Option IO.Error :=
    match abortError? with
    | some abortError => some abortError
    | none =>
        match terminalError? with
        | some terminalError => some terminalError
        | none => bodyError?
  match servingError?, closeFailure? with
  | some servingError, some closeError =>
      throw (.userError s!"{servingError}; the listener close also failed: {closeError}")
  | some servingError, none => throw servingError
  | none, some closeError => throw closeError
  | none, none => pure ()

/-- **Serve one listener on the caller's own carrier loop.** The caller creates, registers and owns `lp` through
`Runtime.withCarrierLoop`; this route binds `addr` on that same loop, announces the bound address and its route,
and accepts on it while `Runtime.runOn` drives the calling thread. It creates, registers, stops and frees no loop
and starts no carrier, so the loop outlives the call and a later operation on it stays the caller's to issue.

Each admitted connection's body is the shared effect, launched with `spawnCallerLane`: its first step is placed on
worker `0`'s pinned lane and `callerRootPush` is its shared-route verb, so the body's continuations and the
accepted connection's published completion route stay on the lane `Runtime.runOn` drains on the calling thread.
The group-shared route keeps its own launch on the shared inject and the pinned group route installs its
accepting carrier's lane; this route's bodies and their `Conn` completion are on the caller's lane instead.
The connection is closed when the body is done with it, by `Conn.serveBody`'s lifetime rule.

**Supported shape: a caller-owned `lp` on the calling thread, with the caller at worker `0` and any carriers at
indices `1+`.** Admitted bodies and their accepted `Conn` completion are placed on the caller's own lane, so they
reach the thread inside `runOn` whether or not carriers are active. A handler's `IO` — a pool client included —
enters through the existing `monadLift` pattern and `Runtime.runOn lp e` against the same loop; that nested `runOn`
keeps its existing shared/stealable root placement, so with carriers active its continuations may resume on a
carrier and this route makes no caller-thread affinity promise for them. `lp` must be the calling thread's
registered loop, which `withCarrierLoop` establishes for its continuation, and a call from a thread that owns no
loop is refused rather than bound on the default context.

An `sc-http-lean` handler can construct its `TransportLeanin.Pool` with this same `lp` and `e`; its client
operations enter that loop through `Runtime.runOn lp e` and follow the nested placement above.

`count? = some n` admits up to `n` connections and returns once it has admitted `n` or a failure stopped
accepting. `count? = none` keeps accepting until a handler failure or an accept failure stops it. Both forms then
drain every admitted body and report the first failure in this order: a refused accept stop, then the first
handler or accept failure, then a drained body's own error. After that drain the serving program attempts the
listener's close, and a close failure never replaces a serving failure the call already observed: with both, the
serving failure is the error and the close failure is appended as context; with no serving failure, the close
failure is the error. Startup — the bind, the address and route queries, and
`announce` — is an IO exception, as it is for the group routes. Any failure after the bind — a query or `announce`
exception, or an exception thrown by `runOn`'s driver — best-effort rolls the bound listener back: the call
attempts the listener's close at most once, in the serving program or in this rollback, and pumps the caller's
loop twice so the queued close work is applied. The call raises the original exception unchanged; when the
rollback itself fails, the raised exception carries the original failure first and the cleanup failure after it. -/
def serveShared (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Shared (Except IO.Error Unit)) : IO (Except IO.Error Unit) := do
  unless ← Io.ownsCarrierLoop do
    throw (.userError
      "Runtime.serveShared: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides")
  let l ← Listener.bind addr
  let closeAttempt ← newServeCloseAttempt
  try
    let boundAddr ← Listener.sockName l
    let route ← Listener.routeOf l
    announce boundAddr route
    runOn lp e (serveSharedProgram e hooks l closeAttempt count? body)
  catch err =>
    let closeFailure? : Option IO.Error ←
      try
        closeListenerOnce closeAttempt l
        pure none
      catch closeError => pure (some closeError)
    -- A close can queue part of its work and then fail, and a program that already attempted the close can
    -- still leave submissions behind when the driver fails. Apply the queue twice, as `runOn` does on finish.
    let pumpOnce : IO (Option IO.Error) :=
      try
        let _ ← Io.npUvRunNowait
        pure none
      catch pumpError => pure (some pumpError)
    let firstPump ← pumpOnce
    let secondPump ← pumpOnce
    let cleanupFailure? :=
      (closeFailure?.orElse (fun _ => firstPump)).orElse (fun _ => secondPump)
    match cleanupFailure? with
    | none => throw err
    | some cleanupError =>
        throw (.userError
          s!"{err}; the post-bind listener rollback also failed: {cleanupError}")

/-- **The loopback address a scenario binds**: `127.0.0.1` and a port. -/
def loopback (port : UInt16 := 0) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

end LeanIn.Runtime

end
