module

public import Std
public import LeanIn.Net.Error
public import LeanIn.Net.Transport
public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Io
public import LeanIn.Async.Machine
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.LaneHandoff.Core
public import LeanIn.Runtime.LaneHandoff.Spsc
public import LeanIn.Runtime.LaneHandoff.Mpsc
public import LeanIn.Runtime.LaneHandoff.MpscControl
public import LeanIn.Runtime.Time
public import LeanIn.Runtime.Scope
public import LeanIn.Runtime.StreamMailbox
public import LeanIn.Task.Error
public import LeanIn.Task.Registry
public import LeanIn.Task.Sync
import LeanIn.Sched.LaneProvenance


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
owner; an ordinary `.exclusive` listener keeps the shared route. A caller-owned accept loop that wants the
ordinary route pinned opts in explicitly: `Conn.servePinned` verifies that the calling step is the connection's
current owner — the accepting carrier before a move, the target loop after `Conn.rehome` — installs that
carrier's pinned delivery route before the body's first step, and runs the `PinnedConn` body there. The accept
chain must therefore stay on the accepting carrier for a connection that has not been moved — a caller-lane
entry such as `Runtime.Spawn.spawnCallerLane` (which `Runtime.serveShared` uses for its accept loop) or an
owner-pinned accept. A general shared-root accept resumes through the shared inject and may land on another
carrier; a `Conn.servePinned` call from there is deliberately refused rather than moved to the loop that owns
the connection. This file keeps the operations' names, types and meanings; what changed is what they run on.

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

**Lane-handoff wake adapters.** This module also exposes the public wake adapters over the merged lane-handoff
modules: `PinnedConn.attachWake` for a pinned connection's owner lane, `SharedWake` for a fixed worker of a shared
executor (scheduler-parked and native-poll modes), and `ExternalWorker` for one dedicated OS thread. Each adapter
returns a retained `WakeRegistration` whose `target` is the strict `ownerPush` composition value for
`Mpsc.attachOwner` and `SpscConsumer.deliverWake`; the target's fallback is a no-op refusal sink and is never a
shared execution route. `ExternalWorker` is the direct consumer target for `Mpsc.attachOwner` (durable arm/wake,
no lost wakeup) and a target for an explicit `SpscConsumer.deliverWake` pump driven from an owner lane or caller;
it is **not** a blocking SPSC consumer, because SPSC exposes no Lean-visible eventfd fd or blocking wait — its
`arm`/`tryDrainWake`/`deliverWake`/`drain` operations are nonblocking. The external worker's producer takes the
worker's short `Std.Mutex` under its queue/admission section, so a producer may briefly block on that lock, and an
accepted task that never quiesces makes `shutdownAndWait` wait unbounded until the task is cancelled or settled.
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
requested explicitly.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.bind (addr : Std.Net.SocketAddress) (backlog : UInt32 := 1024)
    (dualStack : Bool := false) : IO Listener :=
  Io.startListener addr backlog dualStack

/-- The address actually bound, which is what a client needs when the port was ephemeral.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.sockName (l : Listener) : IO Std.Net.SocketAddress :=
  Io.sockName l

/-- **Accept, awaited as one of ours.** A failing accept is a value: a listener whose loop has been retired is
not an abort.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Listener.accept (l : Listener) (_hooks : Hooks) : Task.EAsync IO.Error Conn :=
  Io.accept l

/-- **Accept without waiting**, for `serveUntilStopped`'s poll: a connection the loop has already accepted and
no accept has claimed, or `none`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def Listener.tryAccept (l : Listener) : IO (Option Conn) :=
  Io.tryAccept l

/-- Receive up to `size` bytes. `none` is end of stream, which is not a failure.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.recv (c : Conn) (_hooks : Hooks) (size : UInt64 := 65536) : Task.EAsync IO.Error (Option ByteArray) :=
  Io.recv c size

/-- **The cancelable receive.** One bounded socket read submitted through `Io.recvTimeoutRaw` and raced against
the caller's `stop` with `Runtime.Leaf.race` (the `ReadSlot.recv?` watcher idiom): a completion winner reports the
read's own outcome — `some none` at end of stream, `some (some bytes)` for data, or the read's `IO.Error` — and a
stop winner reports outer `none`. The deadline is armed through `recvTimeoutRaw`'s own timer and, when it wins,
reports `IO.userError "Runtime.Conn: the receive deadline expired"` on the `IO.Error` channel; a deadline winner
consumes nothing, because `recvTimeoutRaw`'s first-wins guard withdraws the parked read and resumes `none`, and
only a read that completed before the timer fired delivers bytes. With `deadline = none` the same single
`recvTimeoutRaw` path runs with a no-op scheduler (`fun _ _ _ => pure ()`), so it degenerates to the plain read
whose completion resolves the cell while the stop watcher still races it.

**The abandoned-read caveat.** This carrier has no slot and no readiness wait, and a raw registration has no
cancellation-to-settlement observer, so a stop winner leaves the underlying read in flight; when it later
completes, its bytes are consumed from the socket into an outcome nobody observes — dropped. This is the same
caveat class the `Transport` module doc records for canceling a parked socket read. When a deadline was also
supplied, the deadline later fires inside `recvTimeoutRaw` and withdraws the parked read, so the abandoned
registration does not linger past the deadline; with no deadline the registration completes when data next
arrives.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.recv? (c : Conn) (hooks : Hooks) (clock : Clock) (stop : Task.Task Unit)
    (deadline : Option Std.Time.Millisecond.Offset) :
    Task.EAsync IO.Error (Option (Option ByteArray)) := do
  let outcomeCell ← monadLift (Task.Join.new : IO (Task.Join (Except IO.Error (Option ByteArray))))
  let doneCell ← monadLift (Task.Join.new : IO (Task.Join Unit))
  let doneToken ← monadLift Task.Cancel.new
  let shared ← Task.EAsync.ofAsync Task.Async.resumeShared
  let schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit :=
    match deadline with
    | some _ => clock.schedule
    | none => fun _ _ _ => pure ()
  let resume : Option (Except IO.Error (Option ByteArray)) → IO Unit := fun r => do
    let outcome : Except IO.Error (Option ByteArray) :=
      match r with
      | some (.ok data) => .ok data
      | some (.error e) => .error e
      | none => .error (.userError "Runtime.Conn: the receive deadline expired")
    Task.Join.resolveFirst outcomeCell shared outcome
    Task.Join.resolveFirst doneCell shared ()
  let _ ← monadLift
    (Io.recvTimeoutRaw c schedule (deadline.getD (Std.Time.Millisecond.Offset.ofNat 0)) 65536 resume)
  let hDone : Task.Task Unit := ⟨doneCell, doneToken⟩
  let stopTask : Task.Async Unit := do
    let _ ← Task.Async.await stop
    pure ()
  let hStop ← Task.EAsync.ofAsync (Task.Async.spawn stopTask)
  let (winner, _) ← Task.EAsync.ofAsync (Runtime.Leaf.race hooks () hDone [hStop])
  if winner = 0 then
    let outcomeToken ← monadLift Task.Cancel.new
    let outcome ← Task.EAsync.ofAsync
      (Task.Async.await
        (show Task.Task (Except IO.Error (Option ByteArray)) from ⟨outcomeCell, outcomeToken⟩))
    match outcome with
    | .ok none => return some none
    | .ok (some bytes) => return some (some bytes)
    | .error e => throw e
  else
    return none

/-- Send one buffer.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.send (c : Conn) (_hooks : Hooks) (data : ByteArray) : Task.EAsync IO.Error Unit :=
  Io.send c data

/-- Send several buffers **as one write**. The buffers go out in order inside one submission, so the peer reads
one segment; the shim copies them into the block the write request owns, which is what it already does for a
single buffer.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.sendAll (c : Conn) (_hooks : Hooks) (data : Array ByteArray) : Task.EAsync IO.Error Unit :=
  Io.sendAll c data

/-- Shut down the write side: how a server says it is done with a connection. The shim closes the connection's
handle on that completion, so the peer reads the end of stream before the socket goes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.shutdown (c : Conn) (_hooks : Hooks) : Task.EAsync IO.Error Unit :=
  Io.shutdown c

/-- **Move a fresh connection to a chosen carrier loop**, before any read or write.

The supported inputs are a fresh connection a listener accepted and a fresh pinned outbound connection from
`Io.connectPinnedChecked`; either is moved before it has performed a read or write. A group-accepted
`PinnedConn` is opaque — `Runtime.serveGroupCarriers` yields only the serving function, so no public
operation hands its `Conn` to this entry without a new API — and that direct route is not part of this
move's contract.

The connection's descriptor is duplicated on the loop that currently owns it and adopted by `target`, whose loop
then owns and services the socket; the returned `Conn` is the moved connection. A successful move closes the
source handle, so the old `Conn` cannot keep performing I/O as a second live connection. The move is a value,
not a panic: an already-used connection, a stopped or gone source or target loop, a target that cannot admit the
descriptor, and a descriptor that cannot be duplicated are all reported as the step's `IO.Error`.

A rehomed pinned connection keeps the delivery route and owner marker it was constructed with, while its
moved-loop owner names the target: `Conn.deliverOnOwner` on the returned connection still reaches the owner
that registered its route, and its I/O is serviced by the target loop.

Success is reported only after the target's own loop has applied the adoption and the source loop has applied the
commit that closes the old descriptor. The step registers parked work on the source loop and on the target loop
before it submits and then wakes both owners: an owner already inside its loop's poll and one parked in its
executor's condition variable are both reached, so an idle-but-live loop applies the transfer rather than
sleeping through it. A target loop with no bound owner or no registered loop cannot apply the work, so the step
refuses immediately with `Io.rehome: the target carrier loop has no bound owner` instead of registering work no
thread will drive. A bound and registered loop with nothing driving it waits rather than reporting a move that
never happened; whether its owner is actually running is the caller's to supply.

A close of the original connection and a move are serialised by the source loop's submission lock. If the move is
admitted first, `Io.close` and `Io.closeWait` on the original handle finish with an ordinary `IO.Error` and the
close is not queued; the moved connection is unaffected. If the close is admitted first, the move finishes with
the close-specific `IO.Error` and the descriptor is never duplicated or adopted.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.rehome (c : Conn) (target : Io.CarrierLoop) : Task.EAsync IO.Error Conn :=
  Io.rehome c target

/-- **The process's own standard output as an async connection.** The first awaiting call adopts descriptor `1`
on the calling thread's own registered carrier loop, duplicating the descriptor and handing only the duplicate to
the loop's pipe-open path; every later call returns the same adopted connection without duplicating or adopting
again. A thread that owns no carrier loop is refused with the self-stdio adoption no-carrier refusal (its own
voice distinct from `Io.affinityNoCarrierMessage`), and `Io.isAffinityNoCarrier` holds for it; nothing is
duplicated or adopted on that refusal. Because the duplicate
shares the open file description with the real descriptor, `uv_pipe_open` sets the channel nonblocking for the
whole process; this applies only to programs that adopt a self end, and a program that never awaits this computation
performs no adoption at all.

`selfStdout` is the same full stream record as every other carrier: pair the returned connection with
`LeanIn.Net.Pipe.connectedStream`, whose `recv?` field is present, but reading your own output channel has no
sensible consumer, so that cancelable-read field is available and not expected to be driven on this end. The
record is the one shared dictionary, and no per-end variant exists. Each send is one `uv_write`, and libuv
queues concurrent writes on the stream in FIFO whole-request order, so concurrent senders interleave whole
sends and a send's payload is never split by another send. Grouping separate sends into one logical line or
record is the caller's discipline; the runtime guarantees whole sends, not grouping across separate sends. **Entry-form classification:** conditionally plain-run-safe — adoption requires the calling thread's registered carrier loop (a listener-bound run and any thread with no loop refuse with the self-stdio adoption no-carrier voice above). Adoption under plain `Runtime.run` supports a single-run exchange, but the loop is released when `run` returns while the adoption singleton keeps returning the stored connection — a later plain `run` fails its first operation with `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop`; carrying the connection across calls requires `Runtime.withCarrierLoop` plus repeated `Runtime.runOn lp e`. See `docs/interface.md` §8.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def selfStdout : Task.EAsync IO.Error Conn :=
  Io.selfStdoutEntry

/-- **The process's own standard input as an async connection.** The first awaiting call adopts descriptor `0`
on the calling thread's own registered carrier loop, duplicating the descriptor and handing only the duplicate to
the loop's pipe-open path; every later call returns the same adopted connection without duplicating or adopting
again. A thread that owns no carrier loop is refused with the self-stdio adoption no-carrier refusal (its own
voice distinct from `Io.affinityNoCarrierMessage`), and `Io.isAffinityNoCarrier` holds for it; nothing is
duplicated or adopted on that refusal. Because the duplicate
shares the open file description with the real descriptor, `uv_pipe_open` sets the channel nonblocking for the
whole process; this applies only to programs that adopt a self end, and a program that never awaits this computation
performs no adoption at all.

`selfStdin` is the full stream record: pair the returned connection with `LeanIn.Net.Pipe.connectedStream`,
whose `recv?` field is present, so cancelable reads are available on the input channel. A send on the returned
connection, when used, follows the same whole-send rule as the output channels: one send is one `uv_write`, libuv
queues concurrent writes in FIFO whole-request order, and grouping across separate sends is caller discipline
rather than a runtime guarantee. **Entry-form classification:** conditionally plain-run-safe — adoption requires the calling thread's registered carrier loop (a listener-bound run and any thread with no loop refuse with the self-stdio adoption no-carrier voice above). Adoption under plain `Runtime.run` supports a single-run exchange, but the loop is released when `run` returns while the adoption singleton keeps returning the stored connection — a later plain `run` fails its first operation with `Io: the handle's carrier loop has been released (for example after plain Runtime.run returned), so the operation cannot submit; open the handle under Runtime.withCarrierLoop and use Runtime.runOn on the same loop`; carrying the connection across calls requires `Runtime.withCarrierLoop` plus repeated `Runtime.runOn lp e`. See `docs/interface.md` §8.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def selfStdin : Task.EAsync IO.Error Conn :=
  Io.selfStdinEntry

/-- **The process's own standard error as an async connection.** The first awaiting call adopts descriptor `2`
on the calling thread's own registered carrier loop, duplicating the descriptor and handing only the duplicate to
the loop's pipe-open path; every later call returns the same adopted connection without duplicating or adopting
again. A thread that owns no carrier loop is refused with the self-stdio adoption no-carrier refusal (its own
voice distinct from `Io.affinityNoCarrierMessage`), and `Io.isAffinityNoCarrier` holds for it; nothing is
duplicated or adopted on that refusal. Because the duplicate
shares the open file description with the real descriptor, `uv_pipe_open` sets the channel nonblocking for the
whole process; this applies only to programs that adopt a self end, and a program that never awaits this computation
performs no adoption at all.

`selfStderr` is the same full stream record as every other carrier: pair the returned connection with
`LeanIn.Net.Pipe.connectedStream`, whose `recv?` field is present, but reading your own error channel has no
sensible consumer, so that cancelable-read field is available and not expected to be driven on this end. The
record is the one shared dictionary, and no per-end variant exists. Each send is one `uv_write`, and libuv
queues concurrent writes on the stream in FIFO whole-request order, so concurrent senders interleave whole
sends and a send's payload is never split by another send. Grouping separate sends into one logical line or
record is the caller's discipline; the runtime guarantees whole sends, not grouping across separate sends. **Entry-form classification:** conditionally plain-run-safe — adoption requires the calling thread's registered carrier loop (plain `Runtime.run`'s fresh branch provides one only for the call's lifetime; a listener-bound run and any thread with no loop refuse with the self-stdio adoption no-carrier voice above), and the loop must outlive the adopted connection; see `docs/interface.md` §8.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def selfStderr : Task.EAsync IO.Error Conn :=
  Io.selfStderrEntry

/-! ## The pinned boundary

A pinned computation belongs to the carrier that owns its connection. Its representation is one runtime step
plus the connection's environment, and it is file-private: a consumer holds a `Pinned` token, composes it with
`Monad`/`MonadExcept`, and hands it back to a route in this file. The only way across to the shared side is the
typed crossing below, and the only way to run arbitrary IO on the owner is `PinnedConn.awaitLeaf`, which
settles the completion through the connection owner's close registration so it resumes on that owner's carrier.

The outbound counterpart of the serving routes is `Runtime.connectPinned`: one call dials a TCP connection
born pinned on the verified owner lane, runs the caller's `PinnedConn → Pinned (Except IO.Error α)` body there
for the whole connection episode, and closes the connection when the body exits — on its return and on its
failure. Dial failures travel on `Io.ConnectFailure`; the body's outcome is the two-arm `PinnedBodyExit`, whose
`done` arm carries the body's value with the connection finished and whose `lost` arm carries the typed cause to
redial. The route adds no select set, timer arm or wake primitive: the body parks on this module's existing
`PinnedConn` operations.
-/

/-- The refusal a pinned waiter reports when the connection owner's executor closed before the awaited work
settled. -/
def pinnedClosedMessage : String :=
  "Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle"

/-- The refusal a pinned finalizer reports when the owner's executor stopped admitting work before it started. -/
def pinnedFinallyRefusedMessage : String :=
  "Pinned.finally: the connection owner's executor stopped accepting work before the finalizer could start; the finalizer was not enqueued; run the finalizer while the owner admits pinned work or account the cleanup on a live owner lane"

/-- The refusal `Pinned.placeOn` reports when the target lane stopped admitting pinned work. -/
def placeOnRefusedMessage (worker : Nat) : String :=
  s!"Pinned.placeOn: worker {worker}'s pinned lane refused the placement because its executor stopped accepting pinned work; the placement was not enqueued; use PlacementPolicy.rerouteShared to deliver the body through the calling step's shared route, or place work while the executor admits pinned work"

/-- The refusal `Pinned.cancelShared` reports when the target owner's executor refused the request's enqueue. -/
def pinnedCancelSharedNoAdmissionMessage : String :=
  "Pinned.cancelShared: the target owner's executor stopped accepting pinned work before the request was enqueued; the cancellation was not delivered; request cancellation from the target's live owner lane before the executor stops"

/-- The refusal `Pinned.cancelShared` reports when the target owner's route is no longer available. -/
def pinnedCancelSharedNoRouteMessage : String :=
  "Pinned.cancelShared: the target owner's route is no longer available, so the cancellation was not enqueued; cancel from the target's owning executor while its route is live"

/-- The owner check refusal when the calling step carries no current firing identity. -/
def connectPinnedOwnerNoIdentityMessage (q : String) : String :=
  s!"{q}: the calling step carries no current firing identity, so the connect's owner cannot be checked; call it from a runtime step on an executor lane"

/-- The owner check refusal when the calling step fires on a different executor than the one supplied. -/
def connectPinnedOwnerWrongExecutorMessage (q : String) : String :=
  s!"{q}: the calling step fires on a different executor than the one given; an equal worker index is not ownership; pass the executor that owns the calling lane"

/-- The owner check refusal when the calling thread is not registered as the supplied executor's lane. -/
def connectPinnedOwnerNotRegisteredMessage (q : String) : String :=
  s!"{q}: the calling thread is not registered as the supplied executor's lane, so the connect's owner cannot be verified; call from a running carrier lane or Runtime.withCarrierLoop with Runtime.runOn"

/-- The owner check refusal when the returned connection identity does not name the calling step's lane. -/
def connectPinnedOwnerIdentityMismatchMessage (q : String) : String :=
  s!"{q}: the returned connection identity does not name the calling step's executor and worker; an equal worker index is not ownership; call the connect on the lane that owns it"

/-- The pinned owner-guard refusal when the calling step carries no current firing identity. -/
def laneOwnerNoIdentityMessage (what : String) : String :=
  s!"{what}: the step carries no current firing identity, so the connection's owner lane cannot be checked; run the operation from a pinned body on the connection's owner lane"

/-- The pinned owner-guard refusal when the calling step fires on a worker other than the connection's owner
worker (or another executor). -/
def laneOwnerWrongWorkerMessage (what : String) (firing owner : Nat) : String :=
  s!"{what}: the step is firing on worker {firing}, not the connection's owner worker {owner} (or it is on another executor); run the operation on the connection's owner lane (for cross-carrier cancellation use Pinned.cancelShared)"

/-- The `Conn.servePinned` refusal when the connection was constructed on a pinned owner route. -/
def servePinnedPinnedRouteMessage : String :=
  "Conn.servePinned: the connection was constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end), so this wrapper does not install its owner route; serve group-listener, pinned-connect and born-pinned stdio connections through their existing serving route instead"

/-- The `Conn.servePinned` refusal when the calling step carries no current firing identity. -/
def servePinnedNoIdentityMessage : String :=
  "Conn.servePinned: the calling step carries no current firing identity, so the connection's current owner cannot be checked; call it from the accepting carrier's lane"

/-- The `Conn.servePinned` refusal when the calling step fires on a different executor than the one given. -/
def servePinnedWrongExecutorMessage : String :=
  "Conn.servePinned: the calling step fires on a different executor than the one given; an equal worker index is not ownership; call it with the executor that owns the calling lane"

/-- The `Conn.servePinned` refusal when the calling thread is not registered as the supplied executor's lane. -/
def servePinnedNotRegisteredMessage : String :=
  "Conn.servePinned: the calling thread is not registered as the supplied executor's lane, so the connection's current owner cannot be verified; call it from a thread registered as the supplied executor's carrier lane"

/-- The `Conn.servePinned` refusal when the connection was not accepted on a carrier loop. -/
def servePinnedNotAcceptedMessage : String :=
  "Conn.servePinned: the connection was not accepted on a carrier loop, so there is no current owner loop to pin it to; serve only a connection accepted on a carrier loop (or use the runtime client route for a connected handle)"

/-- The `Conn.servePinned` refusal when the calling thread is not the connection's current owner thread. -/
def servePinnedOwnerThreadMessage (acceptingThread here : Nat) : String :=
  s!"Conn.servePinned: the connection's current owner is thread {acceptingThread}, not the calling thread {here}; only the connection's current owner may pin it; call Conn.servePinned on the connection's current owner thread"

/-- The `Conn.servePinned` refusal when the connection already has a delivery route installed. -/
def servePinnedAlreadyServedMessage (err : String) : String :=
  s!"Conn.servePinned: the connection already has a delivery route installed, so it was already served: {err}; serve each connection once on its current owner route"

/-- The `Runtime.serveShared` refusal when the serving owner's executor closed admission before the accepted body
could be registered. -/
def serveSharedUnregisteredMessage : String :=
  "Runtime.serveShared: the serving owner's executor closed admission before the accepted body could be registered, so the accepted connection would have no body; start serveShared while the executor admits work, or stop accepting before shutting the executor down"

/-- The `Runtime.serveShared` refusal when a served body settles twice. -/
def serveSharedSettledTwiceMessage : String :=
  "Runtime.serveShared: a served body settled twice; the private body slot was not overwritten; report the duplicate settlement rather than retrying the same body"

/-- The `Runtime.serveGroupCarriers` refusal when the accepted connection belongs to another loop. -/
def serveGroupConnectionAnotherLoopMessage : String :=
  "Runtime.serveGroupCarriers: the accepted connection belongs to another loop, so its pinned body was not launched; do not rehome an accepted connection before serving it on the accepting loop"

/-- The `Runtime.serveGroupCarriers` refusal when no carriers are requested. -/
def serveGroupZeroCarriersMessage : String :=
  "Runtime.serveGroupCarriers: at least one carrier is required, so the group was not started; pass p >= 1"

/-- The `Runtime.serveGroupCarriers` refusal when the requested carriers exceed the executor's workers. -/
def serveGroupCarriersExceedWorkersMessage (p workers : Nat) : String :=
  s!"Runtime.serveGroupCarriers: {p} carriers exceed the executor's {workers} workers; pass p at most the executor's worker count or use an executor with {p} workers"

/-- The error an owner-side waiter reports when the connection owner's executor closed before the awaited work
settled. It is the public result of a `Pinned.await` whose child never completed, of a `Pinned.sleep` whose
timer never fired, and of a `PinnedConn.awaitLeaf` whose effect never completed. -/
private def closedError : IO.Error :=
  .userError pinnedClosedMessage

/-- Whether the calling thread is the runtime's registered lane for the given owner-stop capability. -/
private def registeredOnOwnerLane (cap : Sched.Executor.OwnerStop Task.Item) : BaseIO Bool := do
  match ← Sched.Executor.OwnerStop.firesOnRegisteredLane? cap with
  | some true => pure true
  | _ => pure false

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
  /-- The metered executor's task lifecycle counter set, `none` when the owner's executor is plain. -/
  lifecycle : Option Sched.TaskLifecycle := none
  /-- The ambient `Task.Local` this pinned environment carries, seeded from the firing step's context at the
  entry and installed lexically by `Pinned.withLocal`. -/
  «local» : LeanIn.Task.Local := {}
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
  /-- Enqueue an item on a chosen worker's pinned lane of this connection's executor, reporting the executor's
  admission decision. The worker index resolves the way the executor resolves its own lanes (modulo the carrier
  count), and a refusal leaves the target lane untouched. No default: only a construction site holding the
  executor supplies it. -/
  pinnedPush : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Whether the recorded owner's route is still available, read before a request from another carrier is
  enqueued. A stopped executor keeps its lane values, but no carrier will take an item from them, so a request
  that would land there answers an error instead of leaving a request nothing can settle. No default: a route
  is only live when the construction site says how that is read. -/
  routeLive : IO Bool
  /-- Whether the calling thread is the runtime's registered lane for this connection's owner, consulted when a
  finalizer's first step is refused by a closed owner lane so a stop-drain refusal can run that step inline on the
  registered owner lane while an off-owner refusal keeps the typed accounting. -/
  ownerLaneRegistered : BaseIO Bool
  /-- The connection's once-allocated explicit-close flag, or `none` for a connectionless environment — one built
  by `Pinned.start`/`Pinned.startOn` with no connection — which has no connection close to observe and leaves the
  owner-route check as its only close check. A connection-backed environment carries `some` flag shared with its
  `PinnedConn`, read with one acquire load. -/
  closedFlag : Option AtomicUInt64
  /-- Register a settlement item for this connection owner's pinned lane, answering the number that removes it or
  `none` once the owner's executor has taken its stop registrations. An admitted-lane post-stop registration is
  retained for a chain already in flight. -/
  onStopItem : Task.Item → BaseIO (Option Nat)
  /-- Strict post-close registration for pinned await/sleep: answers `none` once the close is published,
  even from an admitted lane, so a post-stop entry settles closed inline instead of retaining an undrained hook. -/
  onStopItemStrict : Task.Item → BaseIO (Option Nat)
  /-- Retire a stop registration and place the waiter's own settlement on the owner's lane in one committed
  transition (`Executor.commitStopItem`). Refused once the close has published: the stop section has taken the
  registration and places the closed settlement itself, so the caller queues nothing. -/
  commitStop : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- The lane-rechecked owner-origin spelling of `commitStop`: retire the same registration and, when the
  calling thread is the runtime's registered lane for this connection's owner, place the item with the owner's
  lane-only push with no readiness word, broadcast or wake. Any other caller — an unregistered thread, another
  worker, or another executor's same-numbered lane — falls back to `commitStop`'s foreign transition with
  readiness, broadcast and installed wake. The settlement target capability/id and one-shot arbitration are the
  same in both spellings. The awaited, parked and general controlled paths still register and retire their own
  stop hook; a no-controls owner-lane receive may instead settle buffered bytes or end of stream inline without
  registering, committing or waking. -/
  commitStopOwner : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Internal close-slot registration for the no-controls owner-lane receive: it attempts the native owner-close
  wait slot on this connection's owner lane and falls back to the existing `onStopItem` registration when the
  native table refuses. Used only by `fastControlledRecv`. -/
  registerCloseSlot : Task.Item → BaseIO (Option Nat)
  /-- Internal close-slot settlement commit for the no-controls owner-lane receive: a native slot commits on the
  lane-rechecked owner origin (or the foreign close-path wake spelling), and falls back to the existing
  `commitStopOwner` transition for an inject registration. Used only by `fastControlledRecv`. -/
  commitCloseSlotOwner : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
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

/-- Runtime implementation of `Pinned.ofRun`: `Pinned` and its private `Impl` are single-field structures erased to
the runtime step closure, and the private spec's `ofImpl` is the identity, so the runtime value is the step itself. -/
private unsafe def ofRunFast {α : Type} (run : PinnedEnv → Task.EAsync IO.Error α) : Pinned α :=
  unsafeCast run

@[implemented_by ofRunFast, inline] private def ofRun {α : Type} (run : PinnedEnv → Task.EAsync IO.Error α) : Pinned α :=
  ⟨(Pinned.spec α).ofImpl ⟨run⟩⟩

/-- Runtime implementation of `Pinned.run`: the token's runtime representation is its step closure (the private
`Impl` is a single-field structure and the spec's `toImpl` is the identity), so running it applies the token
directly to the environment. -/
private unsafe def runFast {α : Type} (a : Pinned α) (env : PinnedEnv) : Task.EAsync IO.Error α :=
  (unsafeCast a : PinnedEnv → Task.EAsync IO.Error α) env

/-- The runtime step a pinned computation denotes, given its environment. Private: this is `Pinned.run`, and it
is what a route in this file uses to start a handler. No public operation returns the effect it produces. -/
@[implemented_by runFast, inline] private def run {α : Type} (a : Pinned α) : PinnedEnv → Task.EAsync IO.Error α :=
  ((Pinned.spec α).toImpl a.repr).run

/-- The `pure` of pinned computations. A named definition rather than only an instance field because Lean
elaborates an instance body in the exported view, where this file's private helpers are not visible; the
instances below forward to it.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def ret {α : Type} (v : α) : Pinned α :=
  Pinned.ofRun fun _ => pure v

/-- **Read the ambient task-local context.** It reports the local installed on the enclosing pinned
environment: the value seeded from the firing `Task.Ctx.«local»` at the entry, or the innermost enclosing
`Pinned.withLocal` scope's value, and the enclosing value again after the scope.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def «local» : Pinned LeanIn.Task.Local :=
  Pinned.ofRun fun env => ⟨fun k ctx => k (.ok env.«local») ctx⟩

/-- **Run a pinned computation under a local context.** The value is installed in both the pinned environment
and the step `Task.Ctx` for `a`'s scope, and the caller's original `Task.Ctx.«local»` is restored for the
continuation afterwards. The outer environment is not modified, matching `Task.Async.withLocal`.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def withLocal {α : Type} (l : LeanIn.Task.Local) (a : Pinned α) : Pinned α :=
  Pinned.ofRun fun env =>
    let inner := Pinned.run a { env with «local» := l }
    ⟨fun k ctx => inner.step (fun v ctx' => k v { ctx' with «local» := ctx.«local» }) { ctx with «local» := l }⟩

/-- The `bind` of pinned computations. The environment is threaded unchanged, so both halves run with the
connection their runner was given.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def bind {α β : Type} (a : Pinned α) (f : α → Pinned β) : Pinned β :=
  Pinned.ofRun fun env => do
    let v ← Pinned.run a env
    Pinned.run (f v) env

/-- The `throw` of pinned computations: a failure is the value the runtime effect carries, not a panic.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def fail {α : Type} (e : IO.Error) : Pinned α :=
  Pinned.ofRun fun _ => Task.EAsync.fail e

/-- The `tryCatch` of pinned computations: the handler runs in the same environment as the computation it
recovers.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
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
instance below forwards to it.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def ret {α : Type} (v : α) : Shared α :=
  Shared.ofAsync (pure v)

/-- The `bind` of shared computations.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def bind {α β : Type} (a : Shared α) (f : α → Shared β) : Shared β :=
  Shared.ofAsync do
    let v ← Shared.toAsync a
    Shared.toAsync (f v)

instance : Monad Shared where
  pure v := Shared.ret v
  bind a f := Shared.bind a f

end Shared

/-! ### Lane-handoff wake adapters -/

/-- **The kind of lane a wake registration routes to.** A pure tag, observable from any registration:
`.pinned` for a pinned connection's owner lane, `.shared` for one fixed worker of a shared executor, and
`.external` for a dedicated external OS-thread worker. Asserting the tag distinguishes the three adapters without
inspecting a target closure. -/
inductive WakeRouteKind where
  | pinned
  | shared
  | external
deriving Inhabited, BEq, Repr

/-- **Why a wake adapter refused an attach operation.** A pure typed refusal, so callers branch on the
constructor rather than matching error strings: `.wrongOwner` when the calling pinned step is not the
connection's owner, `.alreadyAttached` when the adapter already holds a live registration, `.stopped` when the
executor or external worker has stopped admitting attachments, `.invalidWorker` for an out-of-range shared-worker
index, and `.closed` for an already-closed registration boundary. -/
inductive WakeRefusal where
  | wrongOwner
  | alreadyAttached
  | stopped
  | invalidWorker
  | closed
deriving Inhabited, BEq, Repr

/-- The private representation of one retained wake registration: its id within its owning attachment slot, its
observable route identity, its strict foreign-safe owner push, the atomic closed bit, and the owner-slot detach
hook invoked by `close`. Private: no public eliminator reaches the closure or any owner state. -/
private structure WakeRegImpl where
  /-- The registration's id within its owning attachment slot; a stale close never clears a newer live slot. -/
  id : Nat
  /-- The observable route kind. -/
  kind : WakeRouteKind
  /-- The normalized owner worker for pinned/shared registrations, or `none` for an external worker. -/
  worker? : Option Nat
  /-- The executor identity token for pinned/shared registrations, or `none` for an external worker. -/
  token? : Option Sched.Executor.OwnerToken
  /-- The strict owner push: the adapter's foreign-safe admission verb, refusing without a shared fallback. -/
  pushCore : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- The closed bit: `0` open, `1` closed, stored release and read acquire. -/
  closed : AtomicUInt64
  /-- The owner-slot detach hook: clears the matching live registration id and leaves any newer one alone. -/
  onClose : Nat → IO Unit

/-- The operations behind a wake registration, kept in a private spec so the public type has no public
eliminator: no `casesOn` can reach the push closure, owner token, atomic closed word or detach hook behind one. -/
private structure WakeRegSpec where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap a private implementation. -/
  ofImpl : WakeRegImpl → ty
  /-- Unwrap a value inside this file. -/
  toImpl : ty → WakeRegImpl

private def wakeRegSpecImpl : WakeRegSpec where
  ty := WakeRegImpl
  ofImpl := id
  toImpl := id

private opaque wakeRegSpec : WakeRegSpec := wakeRegSpecImpl

/-- **A retained wake registration.** An opaque token handed out by a wake adapter's attach operation and held for
the lifetime of one attachment: it carries its route kind, optional owner worker, owner executor token, one
attachment slot and its closed bit, with no public constructor, field or eliminator. `target` yields the strict
composition value for `Mpsc.attachOwner` and `SpscConsumer.deliverWake`; `close` detaches it idempotently, after
which its prompts are refused and its owning adapter may hand out a fresh registration. -/
def WakeRegistration : Type := wakeRegSpec.ty

private def WakeRegistration.mkImpl (impl : WakeRegImpl) : WakeRegistration :=
  wakeRegSpec.ofImpl impl

private def WakeRegistration.toImpl (r : WakeRegistration) : WakeRegImpl :=
  wakeRegSpec.toImpl r

namespace WakeRegistration

/-- **The route kind of a registration.** A pure observation of the immutable tag `WakeRegistration` was created
with; no state is read or changed. **Awaitability:** plumbing — runtime plumbing/registry substrate; not
machine-awaitable. -/
def routeKind (r : @& WakeRegistration) : BaseIO WakeRouteKind :=
  pure (WakeRegistration.toImpl r).kind

/-- **The normalized owner worker of a registration**, when it has one: `some w` for a pinned or shared
registration and `none` for an external-worker registration. A pure identity observation.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def ownerWorker? (r : @& WakeRegistration) : BaseIO (Option Nat) :=
  pure (WakeRegistration.toImpl r).worker?

/-- **Whether a registration belongs to the given executor token and worker.** Both halves are compared:
`OwnerToken.same` against the registration's captured token (so the same worker index of another executor is not a
match) and equality with its stored normalized worker index. An external registration records no token or worker
and always answers `false`. The writable `Ctx.worker` field is never consulted.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def matchesOwner (r : @& WakeRegistration) (token : Sched.Executor.OwnerToken) (worker : Nat) :
    BaseIO Bool :=
  let impl := WakeRegistration.toImpl r
  match impl.token?, impl.worker? with
  | some t, some w => pure (Sched.Executor.OwnerToken.same t token && w == worker)
  | _, _ => pure false

/-- **The strict composition target of this registration.** The target's `ownerPush` is the registration's strict
owner push, gated by its closed bit: a closed registration reports `.refused` and enqueues nothing, an open one
reports the adapter's own admission decision. A refusal is observable on the handoff result or refusal count (for
example `SpscWakeDispatch.ownerRefused` or `Mpsc.ownerWakeRefusedCount`), never as a queued item. The target's
`fallback` is a no-op refusal sink — it runs no pinned work and is never a shared execution route; the handoff
modules' strict delivery paths (`Mpsc` and `SpscConsumer.deliverWake`) call only `ownerPush` and never the
fallback. No `needsWake` flag or public kick is exposed. **Awaitability:** pure — pure accessor returning a value;
no monadic effect. -/
def target (r : WakeRegistration) : LaneHandoff.WakeTarget :=
  let impl := WakeRegistration.toImpl r
  { ownerPush := some (fun it => do
      if (← AtomicUInt64.loadAcquire impl.closed) != 0 then pure .refused else impl.pushCore it)
    fallback := fun _ => pure () }

/-- **Whether a registration has been closed or detached.** Reads the registration's atomic closed bit with an
acquire load; `true` after `close` and `false` before. A stopped executor or worker refuses prompts through its
admission path, which is a separate fact from this bit.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def isClosed (r : @& WakeRegistration) : BaseIO Bool := do
  return (← AtomicUInt64.loadAcquire (WakeRegistration.toImpl r).closed) != 0

/-- **Close and detach this registration, idempotently.** Sets the closed bit so future prompts through
`target.ownerPush` report `.refused` and enqueue nothing, then clears the owning adapter's live slot only when the
slot still holds this registration's id, so a stale registration's close can never disturb a newer attachment.
Repeated calls are harmless; handoff queue state is not changed by the call itself.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close (r : @& WakeRegistration) : IO Unit := do
  let impl := WakeRegistration.toImpl r
  AtomicUInt64.storeRelease impl.closed 1
  impl.onClose impl.id

end WakeRegistration

/-- **The result of an adapter's attach operation.** `.attached` carries the one live retained registration;
`.refused` carries the typed reason the adapter declined to attach. -/
inductive WakeAttachResult where
  | attached (registration : WakeRegistration)
  | refused (reason : WakeRefusal)

/-- The private state of one attachment slot: the next registration id and the single live registration, or
`none` after a close. The lock makes install and matching-id clear one transition. -/
private structure WakeSlotState where
  nextId : Nat := 0
  live : Option (Nat × WakeRegistration) := none

/-- One adapter's private one-live-registration attachment cell. -/
private structure WakeSlot where
  state : Std.Mutex WakeSlotState

private def WakeSlot.new : IO WakeSlot := do
  let state ← Std.Mutex.new ({} : WakeSlotState)
  pure { state := state }

/-- Install one registration when the slot is free: allocates the next id and builds the registration under the
same lock, so two attaches cannot both win. The `make` callback is pure (all IO cells it needs are allocated by the
caller before this call). -/
private def WakeSlot.attach (slot : WakeSlot) (make : Nat → WakeRegistration) :
    IO (Option WakeRegistration) :=
  slot.state.atomically do
    let st ← get
    match st.live with
    | some _ => pure none
    | none =>
        let id := st.nextId
        let reg := make id
        set { st with nextId := id + 1, live := some (id, reg) }
        pure (some reg)

/-- Clear the live registration only when its id still matches `id`: a stale registration's close leaves a newer
attachment in place. -/
private def WakeSlot.detach (slot : WakeSlot) (id : Nat) : IO Unit :=
  slot.state.atomically do
    let st ← get
    match st.live with
    | some (lid, _) => if lid == id then set { st with live := none } else pure ()
    | none => pure ()

/-- Close the currently live registration, if any, and leave the slot free for a fresh attach. -/
private def WakeSlot.closeLive (slot : WakeSlot) : IO Unit := do
  let live? ← slot.state.atomically do
    return (← get).live
  match live? with
  | some (_, reg) => WakeRegistration.close reg
  | none => pure ()

/-- The private representation of a shared-executor wake setup handle: the fixed normalized worker, the
executor's minted token, the strict foreign-safe pinned push for that worker, the executor's stopping read, and
the one-live-registration attachment cell. -/
private structure SharedWakeImpl where
  worker : Nat
  token : Sched.Executor.OwnerToken
  pushCore : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  stopped : IO Bool
  slot : WakeSlot

/-- The operations behind a `SharedWake`, kept in a private spec so the public type has no eliminator and no
caller can reach its executor closure or slot state. -/
private structure SharedWakeSpec where
  ty : Type
  ofImpl : SharedWakeImpl → ty
  toImpl : ty → SharedWakeImpl

private def sharedWakeSpecImpl : SharedWakeSpec where
  ty := SharedWakeImpl
  ofImpl := id
  toImpl := id

private opaque sharedWakeSpec : SharedWakeSpec := sharedWakeSpecImpl

/-- **A setup handle for one fixed worker of a shared executor.** It captures the executor's minted token and the
normalized worker index, and owns one attachment slot; it performs no owner-lane validation at setup, so setup may
run on any thread. Calling `attach` returns the single live `WakeRegistration` whose strict push is
`Sched.Executor.tryPushPinnedRaw e worker` — the foreign-safe pinned-lane push that sets readiness, broadcasts to
a scheduler-parked owner and runs the installed carrier wake for a native-poll-parked owner — or a typed refusal.
`close` closes the live registration and allows a fresh attach; a stale old registration stays closed. -/
def SharedWake : Type := sharedWakeSpec.ty

private def SharedWake.ofImpl (impl : SharedWakeImpl) : SharedWake := sharedWakeSpec.ofImpl impl
private def SharedWake.toImpl (w : SharedWake) : SharedWakeImpl := sharedWakeSpec.toImpl w

namespace SharedWake

/-- **Create the setup handle for one fixed, normalized worker of a shared executor.** `worker` must be in
`[0, e.workerCount)`; an out-of-range index is refused loudly with a typed `IO.Error.userError` naming the worker
and the executor's worker count rather than normalized silently. On success the normalized worker index (equal to
`worker` when accepted) is observable through `ownerWorker?`; no attach has happened yet.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new {cap : Nat} (e : Executor cap) (worker : Nat) : IO SharedWake := do
  let count := Sched.Executor.workerCount e
  if worker >= count then
    throw (IO.userError s!"SharedWake.new: worker {worker} is outside the executor's {count} workers; pass a normalized worker index below {count}")
  let normalized := worker % count
  let slot ← WakeSlot.new
  pure (SharedWake.ofImpl {
    worker := normalized
    token := Sched.Executor.ownerToken e
    pushCore := fun it =>
      Sched.Executor.tryPushPinnedRaw e normalized (Task.Item.sendable it).val
    stopped := e.isStopping
    slot := slot })

/-- **Attach the one live wake registration for this worker.** Refuses `.stopped` when the executor has stopped
admitting work, `.alreadyAttached` when a live registration is already held, and otherwise returns `.attached` with
a fresh registration whose route kind is `.shared`, owner worker is the normalized worker, and strict push is
`Sched.Executor.tryPushPinnedRaw e worker`. The registration's `matchesOwner` compares the captured executor token
and normalized worker together. **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def attach (w : @& SharedWake) : IO WakeAttachResult := do
  let impl := SharedWake.toImpl w
  if ← impl.stopped then
    pure (.refused .stopped)
  else
    let closed ← AtomicUInt64.new 0
    let make (id : Nat) : WakeRegistration :=
      WakeRegistration.mkImpl {
        id := id
        kind := .shared
        worker? := some impl.worker
        token? := some impl.token
        pushCore := impl.pushCore
        closed := closed
        onClose := fun rid => WakeSlot.detach impl.slot rid }
    match ← WakeSlot.attach impl.slot make with
    | some reg => pure (.attached reg)
    | none => pure (.refused .alreadyAttached)

/-- **The fixed normalized worker index this handle targets.** A pure identity observation.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def ownerWorker? (w : @& SharedWake) : BaseIO Nat :=
  pure (SharedWake.toImpl w).worker

/-- **Close the live wake registration, if any, and free the slot for a fresh attach.** The closed registration
stays closed (its prompts are refused and its `close` is idempotent); a later `attach` returns a new registration
with a fresh id, and closing the old registration afterwards cannot clear that newer attachment.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close (w : @& SharedWake) : IO Unit :=
  WakeSlot.closeLive (SharedWake.toImpl w).slot

end SharedWake

/-- The admittance phase of an external worker: `open` admits spawns, attachments and wake prompts; `closing`
refuses new spawns, attachments and wake prompts while the thread drains queued items and internal continuations
of already-accepted tasks; `stopped` is terminal once the thread has exited. -/
private inductive ExternalPhase where
  | open
  | closing
  | stopped
deriving BEq

/-- The external worker's own state under its target-local lock: the FIFO item queue, admittance phase, the
single live wake registration, the next registration id and the first recorded item failure. -/
private structure ExternalWorkerState where
  phase : ExternalPhase := .open
  queue : LeanIn.Deque Task.Item := {}
  nextId : Nat := 0
  live : Option (Nat × WakeRegistration) := none
  failure : Option IO.Error := none

/-- The private state of one external worker: one short mutex over the queue/admission bookkeeping and one
condvar the dedicated OS thread parks on. -/
private structure ExternalWorkerImpl where
  state : Std.Mutex ExternalWorkerState
  cv : Std.Condvar

/-- The operations behind an `ExternalWorker`, kept in a private spec so the public type has no eliminator and no
caller can reach its queue, lock or condvar. -/
private structure ExternalWorkerSpec where
  ty : Type
  ofImpl : ExternalWorkerImpl → ty
  toImpl : ty → ExternalWorkerImpl

private def externalWorkerSpecImpl : ExternalWorkerSpec where
  ty := ExternalWorkerImpl
  ofImpl := id
  toImpl := id

private opaque externalWorkerSpec : ExternalWorkerSpec := externalWorkerSpecImpl

/-- **An external OS-thread worker for lane handoffs.** One dedicated OS thread (`IO.asTask` with
`Task.Priority.dedicated`), a target-local `Std.Mutex`/`Std.Condvar`, a FIFO `Task.Item` queue and admittance
state (`open`/`closing`/`stopped`). It runs every queued item on that thread with `Task.Item.fireWith 0`; a task
started with `spawn` gets a private `Task.Ctx` whose routes all enqueue back onto this worker, with no executor
token, owner stop or owner wake, so a parked MPSC continuation is delivered back to the same external thread.

`ExternalWorker` is the direct consumer target for `Mpsc.attachOwner` (durable arm/wake) and a target for an
explicit `SpscConsumer.deliverWake` pump driven from an owner lane or caller: the pump item is enqueued on the
dedicated thread and runs there. It is **not** a blocking SPSC consumer — SPSC exposes no Lean-visible eventfd fd
or blocking wait, so `arm`/`tryDrainWake`/`deliverWake`/`drain` are nonblocking polling/drain operations and an
autonomous blocking SPSC wait on the external thread is unsupported without a new C/eventfd API. Producers take the
worker's short lock (`Std.Mutex`) to enqueue or admit, so a producer may briefly block on that lock. -/
def ExternalWorker : Type := externalWorkerSpec.ty

private def ExternalWorker.ofImpl (impl : ExternalWorkerImpl) : ExternalWorker :=
  externalWorkerSpec.ofImpl impl

private def ExternalWorker.toImpl (w : ExternalWorker) : ExternalWorkerImpl :=
  externalWorkerSpec.toImpl w

/-- Enqueue an internal continuation of an already-accepted task while the thread lives (`open` or `closing`).
Under the worker's lock the push appends to the FIFO queue and notifies the thread; a `stopped` worker has no
thread left to serve it and accepts nothing. -/
private def ExternalWorker.enqueueInternal (impl : ExternalWorkerImpl) (it : Task.Item) :
    BaseIO Unit := do
  impl.state.atomically do
    let st ← get
    if st.phase == .stopped then
      pure ()
    else
      set { st with queue := st.queue.push it }
      impl.cv.notifyOne

/-- The wake-prompt push of an external registration. The registration's live id and the worker's `open`
admission predicate are checked under the same target-local lock that appends and notifies, so a prompt is either
accepted and queued before the close/stop transition or refused — never silently lost. A closed registration,
closing/stopped worker, or a prompt whose registration is not the live one answers `.refused` and enqueues
nothing. -/
private def ExternalWorker.pushWake (impl : ExternalWorkerImpl) (id : Nat) (it : Task.Item) :
    BaseIO Sched.Executor.PinnedAdmission := do
  let admitted ← impl.state.atomically do
    let st ← get
    let live := match st.live with
      | some (lid, _) => lid == id
      | none => false
    if st.phase == .open && live then
      set { st with queue := st.queue.push it }
      impl.cv.notifyOne
      return true
    else
      return false
  pure (if admitted then .accepted else .refused)

/-- Clear the live registration only when its id still matches: a stale registration's close leaves a newer
attachment in place. -/
private def ExternalWorker.detachLive (impl : ExternalWorkerImpl) (id : Nat) : IO Unit := do
  impl.state.atomically do
    let st ← get
    match st.live with
    | some (lid, _) => if lid == id then set { st with live := none } else pure ()
    | none => pure ()

/-- **The dedicated OS thread's loop.** Park on the worker's condvar until the queue is nonempty or the worker is
closing/stopped, pop the oldest item, and fire it at index 0. A closing worker drains every queued item and every
internal continuation accepted while it lives, then marks itself `stopped` and wakes waiters once the queue is
empty. An uncaught step exception records the first failure, closes admission, drops the remaining queue, marks
`stopped` and wakes `shutdownAndWait` waiters; the failure is rethrown by `shutdownAndWait` on the caller thread. -/
private partial def ExternalWorker.workerLoop (impl : ExternalWorkerImpl) : IO Unit := do
  let mut go := true
  while go do
    let item? ← impl.state.atomicallyOnce impl.cv
      (pred := do
        let st ← get
        return st.queue.size > 0 || st.phase != .open)
      (k := do
        let st ← get
        match st.phase with
        | .stopped => return none
        | .closing =>
            if st.queue.size == 0 then
              set { st with phase := .stopped }
              impl.cv.notifyAll
              return none
            else
              let (popped?, queue') := st.queue.pop
              match popped? with
              | some it =>
                  set { st with queue := queue' }
                  return some it
              | none =>
                  set { st with phase := .stopped }
                  impl.cv.notifyAll
                  return none
        | .open =>
            let (popped?, queue') := st.queue.pop
            match popped? with
            | some it =>
                set { st with queue := queue' }
                return some it
            | none => return none)
    match item? with
    | some it =>
        try
          it.fireWith 0
        catch err =>
          impl.state.atomically do
            let st ← get
            let st' := if st.failure.isNone then { st with failure := some err } else st
            set { st' with phase := .stopped, queue := {} }
            impl.cv.notifyAll
          go := false
    | none => go := false

namespace ExternalWorker

/-- **Start one external worker and its dedicated OS thread.** Allocates the target-local mutex/condvar state and
starts one `IO.asTask` at `Task.Priority.dedicated` running the queue loop. The thread handle is dropped: the loop's
own closing/empty predicate ends its shift, and `shutdownAndWait` observes the `stopped` state. No executor is
involved and no token, owner stop or owner wake exists for the thread.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def new : IO ExternalWorker := do
  let state ← Std.Mutex.new ({} : ExternalWorkerState)
  let cv ← Std.Condvar.new
  let impl : ExternalWorkerImpl := { state := state, cv := cv }
  let w := ExternalWorker.ofImpl impl
  let _ ← IO.asTask (do
    try
      ExternalWorker.workerLoop impl
    catch err =>
      impl.state.atomically do
        let st ← get
        let st' := if st.failure.isNone then { st with failure := some err } else st
        set { st' with phase := .stopped, queue := {} }
        impl.cv.notifyAll) _root_.Task.Priority.dedicated
  pure w

/-- **Start one computation on the external worker's dedicated OS thread.** Admits under the worker lock only
while the phase is `open`: creates the task's `Task.Join` cell and `Task.Cancel`, enqueues the root
`Item.ofIndexed (some cancel)` and notifies the thread. A closing or stopped worker throws a typed
`IO.Error.userError` and enqueues nothing. The task's private `Task.Ctx` is built like `Task.Ctx.unbound` with
`resume`, `routeAt` and `resumeShared` all enqueueing back onto the same worker queue, `ownerWake := none`,
`ownerStop := none`, `executorToken := none`, `workerKnown := false` and `«local» := {}`; `Item.ofDeferred`
re-binding at index 0 keeps those routes because `routeAt` is the constant worker enqueue. Completion calls
`Task.settleCompleted` through the worker's enqueue route, so `Task.Async.await` works from any thread; typed
failures stay in `Task.EAsync`/computed values, and a cancellation skips queued/unrun steps through
`Item.fireWith` without interrupting a running step. An uncaught step exception is recorded, closes admission,
wakes `shutdownAndWait` waiters and is rethrown by `shutdownAndWait`.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawn {α : Type} (w : @& ExternalWorker) (a : Task.Async α) :
    IO (Task.Task α) := do
  let impl := ExternalWorker.toImpl w
  let cell ← (Task.Join.new : IO (Task.Join α))
  let cancel ← Task.Cancel.new
  let h : Task.Task α := ⟨cell, cancel⟩
  let enqueue : Task.Item → BaseIO Unit := fun it => ExternalWorker.enqueueInternal impl it
  let ctx : Task.Ctx := Task.Ctx.unbound cancel enqueue
  let root : Task.Item :=
    Task.Item.ofIndexed (some cancel) (fun _ =>
      a.step (fun v ctx' => Task.settleCompleted h ctx'.resume v) ctx)
  let admitted ← impl.state.atomically do
    let st ← get
    if st.phase == .open then
      set { st with queue := st.queue.push root }
      impl.cv.notifyOne
      return true
    else
      return false
  unless admitted do
    throw (IO.userError "ExternalWorker.spawn: the worker is closing or stopped, so the task was not enqueued")
  pure h

/-- **Attach the one live wake registration for this external worker.** `.alreadyAttached` while a registration is
live in an `open` worker, `.refused .stopped` when the worker is closing or stopped; otherwise returns `.attached`
with a registration whose route kind is `.external`, `ownerWorker?` is `none`, and `matchesOwner` is always
`false`. The registration's `target.ownerPush` enqueues one wake item under the same target-local lock that checks
the `open` predicate and the registration's live id, and notifies the thread, returning `.accepted`; once the
registration is closed or the worker is closing/stopped it returns `.refused` and never enqueues a stale prompt.
There is no shared fallback. **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def attachWake (w : @& ExternalWorker) : IO WakeAttachResult := do
  let impl := ExternalWorker.toImpl w
  let closed ← AtomicUInt64.new 0
  impl.state.atomically do
    let st ← get
    match st.phase with
    | .open =>
        match st.live with
        | some _ => return WakeAttachResult.refused .alreadyAttached
        | none =>
            let id := st.nextId
            let reg := WakeRegistration.mkImpl {
              id := id
              kind := .external
              worker? := none
              token? := none
              pushCore := fun it => ExternalWorker.pushWake impl id it
              closed := closed
              onClose := fun rid => ExternalWorker.detachLive impl rid }
            set { st with nextId := id + 1, live := some (id, reg) }
            return WakeAttachResult.attached reg
    | _ => return WakeAttachResult.refused .stopped

/-- **Idempotently stop the worker and wait for its thread to exit.** Takes the worker lock, moves an `open`
worker to `closing` (refusing new spawns, attachments and wake prompts) and wakes the thread. The thread drains
every queued item and every internal continuation enqueued by already-accepted tasks while it lives, then marks
`stopped` and exits once the queue is empty; this call waits until `stopped`. If an uncaught step exception was
recorded, it is rethrown here after the wait. No forced interrupt exists: accepted work that never quiesces makes
this wait unbounded until it is cancelled or settled, and blocked task handles are not guaranteed to settle after
stop. **Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def shutdownAndWait (w : @& ExternalWorker) : IO Unit := do
  let impl := ExternalWorker.toImpl w
  impl.state.atomically do
    let st ← get
    if st.phase == .open then
      set { st with phase := .closing }
    else
      pure ()
    impl.cv.notifyAll
  impl.state.atomicallyOnce impl.cv
    (pred := do return (← get).phase == .stopped)
    (k := pure ())
  let failure? ← impl.state.atomically do
    let st ← get
    return st.failure
  match failure? with
  | some err => throw err
  | none => pure ()

end ExternalWorker

/-- The representation of a pinned connection: the socket its handler drives and the environment the handler
runs with. -/
private structure PinnedConnImpl where
  /-- The connection this handler drives. -/
  conn : Conn
  /-- The environment the handler runs with. -/
  env : PinnedEnv
  /-- The fired owner-lane context bound by one pinned-body route run for the `PinnedConn` handed to its
  body, or `none` for a connection no route run has bound. -/
  boundCtx : Option Task.Ctx := none
  /-- The connection's private wake attachment cell: at most one live `WakeRegistration` at a time, cleared by
  that registration's `close` only while its id still matches. -/
  wakeSlot : WakeSlot
  /-- The connection-closed flag: allocated once with the connection, set release after a close succeeds in
  `PinnedConn.close`, `PinnedConn.serve`, or route teardown, and read by the environment's connection-closed
  check, the eager receive/send gates and `PinnedConnState.closed` with one acquire load. -/
  closedFlag : AtomicUInt64
  /-- The connection-private explicit-close flag: allocated once with the connection, set release only by
  `PinnedConn.close` after `Io.close` succeeds, and never cleared. Read by readiness snapshots and delegated
  close classification; owner stop and route teardown leave it unset. -/
  explicitCloseFlag : AtomicUInt64
  /-- This connection episode's private identity token, allocated once by `ofConn` and copied by record updates
  such as the per-run owner-lane binding; only this file compares it to tell the carried connection from another
  one. -/
  identity : UInt64
  /-- The sticky peer end-of-stream flag: allocated once with the connection, set release by
  `PinnedConn.readEvent` after a read reports end of stream, and never cleared. -/
  peerClosedFlag : AtomicUInt64
  /-- The sticky peer-reset flag: allocated once with the connection, set release by `PinnedConn.readEvent`
  after a read reports a reset-class failure, and never cleared. -/
  peerResetFlag : AtomicUInt64
  /-- The write-shutdown flag: allocated once with the connection, set release after `PinnedConn.shutdown`
  succeeds, and never cleared. -/
  writeShutdownFlag : AtomicUInt64
  /-- The connection-private lookahead buffer: bytes moved out of the native read buffer by a readiness
  observation but not yet consumed by a receive. Touched only on the owner lane; every receive surface drains
  it before any native read. -/
  lookahead : IO.Ref ByteArray
  /-- The readiness-observed peer half-close flag: allocated once with the connection, set release when
  `PinnedConn.observeReadiness`/`PinnedConn.readinessAsync` observes a repeatable end of stream or a `PinnedConn`
  receive surface surfaces a clean end of stream, and never cleared. Kept separate from the `PinnedConn.readEvent`
  peer-closed flag. -/
  readinessHalfClosedFlag : AtomicUInt64
  /-- The readiness-observed peer-reset flag: allocated once with the connection, set release when
  `PinnedConn.readinessAsync` or a `PinnedConn` receive surface surfaces a reset-class read failure, and never
  cleared. Kept separate from the `PinnedConn.readEvent` peer-reset flag. -/
  readinessResetFlag : AtomicUInt64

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

/-- A typed readiness event observed by one `PinnedConn.readEvent` read. -/
inductive PinnedConnEvent where
  /-- A read returned bytes, preserved as read with no copy or truncation. -/
  | readable (bytes : ByteArray)
  /-- The peer ended its write side, as observed by an end-of-stream read. -/
  | peerClose
  /-- The peer reset the connection, as classified from the read failure. -/
  | peerReset
deriving BEq, Inhabited

/-- `Repr` for `PinnedConnEvent` is written out because this Lean version has no `Repr ByteArray`
instance; the readable summary carries the byte count. -/
instance : Repr PinnedConnEvent where
  reprPrec ev prec :=
    match ev with
    | .readable bytes =>
        Repr.reprPrec (s!"PinnedConnEvent.readable ({bytes.size} bytes)") prec
    | .peerClose => Repr.reprPrec "PinnedConnEvent.peerClose" prec
    | .peerReset => Repr.reprPrec "PinnedConnEvent.peerReset" prec

/-- A monotonic snapshot of a pinned connection's observed state flags. -/
structure PinnedConnState where
  /-- Whether the connection was explicitly closed. -/
  closed : Bool := false
  /-- Whether `PinnedConn.shutdown` completed successfully. -/
  writeShutdown : Bool := false
  /-- Whether `PinnedConn.readEvent` observed peer end of stream. -/
  peerClosed : Bool := false
  /-- Whether `PinnedConn.readEvent` observed a peer reset. -/
  peerReset : Bool := false
deriving BEq, Repr, Inhabited

/-- One non-consuming readiness snapshot of a pinned connection. -/
structure PinnedConnReadiness where
  /-- At least one pending byte is available to a following read. -/
  readable : Bool := false
  /-- Bytes held in the connection's lookahead buffer (a lower bound on readable pending bytes). -/
  pendingBytes : Nat := 0
  /-- The peer ended its write side (a clean end of stream was observed by a readiness observation or a
  `PinnedConn` receive surface); the read side remains drainable. -/
  peerHalfClosed : Bool := false
  /-- A reset-class transport failure or full-close-class peer reset was observed by `PinnedConn.readinessAsync`
  or a `PinnedConn` receive surface. -/
  peerReset : Bool := false
  /-- The connection was explicitly closed locally through `PinnedConn.close` (the connection-private
  explicit-close flag); owner executor stop or route teardown does not set it. -/
  closed : Bool := false
  /-- The local write side was shut down through `PinnedConn.shutdown`. -/
  writeShutdown : Bool := false
deriving BEq, Repr, Inhabited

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

/-- **Whether a step's firing lane is the owner lane `token` at `worker`.** Both halves are compared, so the same
numeric index on another executor is not ownership; an absent lane is not ownership either. Only the opaque
current identity is read — never the writable `worker`/`workerKnown` pair, which is scheduling metadata rather
than proof of the caller. -/
private def laneOwns (lane? : Option (Sched.Executor.OwnerToken × Nat))
    (token : Sched.Executor.OwnerToken) (worker : Nat) : Bool :=
  match lane? with
  | some (t, w) => Sched.Executor.OwnerToken.same t token && w == worker
  | none        => false

/-- **The step's own firing lane**, read at the step that is running: the executor token plus normalized worker
index the opaque current identity names. A pinned operation compares it with a connection's/child's owner, so a
step with no current identity is treated as foreign rather than falling back to a writable worker field. -/
private def stepOwnerLane? : Task.Async (Option (Sched.Executor.OwnerToken × Nat)) :=
  ⟨fun k ctx => k ctx.currentOwnerLane? ctx⟩

/-- The refusal a pinned guard reports when the step's firing lane is absent or names another lane. The opaque
token is not printed; the message distinguishes an absent identity from a different worker. -/
private def laneRefusal (what : String) (lane? : Option (Sched.Executor.OwnerToken × Nat))
    (owner : Nat) : IO.Error :=
  match lane? with
  | none => .userError (laneOwnerNoIdentityMessage what)
  | some (_, w) => .userError (laneOwnerWrongWorkerMessage what w owner)

namespace PinnedConn

/-- Read a connection's once-allocated explicit-close flag with one acquire load. -/
private def atomicClosedRead (flag : AtomicUInt64) : IO Bool := do
  return (← AtomicUInt64.loadAcquire flag) != 0

/-- Read one monotonic connection flag with one acquire load. -/
private def atomicFlagRead (flag : AtomicUInt64) : IO Bool := do
  return (← AtomicUInt64.loadAcquire flag) != 0

/-- Set one monotonic connection flag release, skipping the store when it is already set. -/
private def markFlag (flag : AtomicUInt64) : IO Unit := do
  if !(← atomicFlagRead flag) then
    AtomicUInt64.storeRelease flag 1
/-- Module-wide lock-free source of pinned-connection identity tokens, carried in an `Option` cell because
`AtomicUInt64` has no `Inhabited` instance for an `initialize`-bound constant. -/
private initialize connIdentityCounter : IO.Ref (Option AtomicUInt64) ← do
  let cell ← AtomicUInt64.new 0
  IO.mkRef (some cell)

/-- Allocate the next nonzero pinned-connection identity token. -/
private def freshIdentity : IO UInt64 := do
  match ← connIdentityCounter.get with
  | some cell => pure ((← AtomicUInt64.fetchAddRelaxed cell 1) + 1)
  | none => throw (IO.userError "PinnedConn: the connection identity counter is unavailable")

/-- Build a pinned connection from the socket, the executor identity and the worker that owns it. Private: a route
in this file constructs one only after installing that worker's delivery route on the connection. -/
private def ofConn (c : Conn) (owner : Nat) (executorToken : Sched.Executor.OwnerToken)
    (cleanupPush ownerPush : Task.Item → BaseIO Unit)
    (admissionPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission)
    (pinnedPush : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission) (routeLive : IO Bool)
    (ownerLaneRegistered : BaseIO Bool)
    (onStopItem onStopItemStrict : Task.Item → BaseIO (Option Nat))
    (commitStop : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission)
    (commitStopOwner : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission)
    (registerCloseSlot : Task.Item → BaseIO (Option Nat))
    (commitCloseSlotOwner : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission)
    (cancelStop : Nat → IO Unit) (lifecycle : Option Sched.TaskLifecycle := none)
    (localCtx : LeanIn.Task.Local := {}) : IO PinnedConn := do
  let wakeSlot ← WakeSlot.new
  let closedFlag ← AtomicUInt64.new 0
  let explicitCloseFlag ← AtomicUInt64.new 0
  let identity ← freshIdentity
  let peerClosedFlag ← AtomicUInt64.new 0
  let peerResetFlag ← AtomicUInt64.new 0
  let writeShutdownFlag ← AtomicUInt64.new 0
  let lookahead ← IO.mkRef ByteArray.empty
  let readinessHalfClosedFlag ← AtomicUInt64.new 0
  let readinessResetFlag ← AtomicUInt64.new 0
  pure ((PinnedConn.spec).ofImpl ⟨c, {
    owner := owner
    executorToken := executorToken
    lifecycle := lifecycle
    «local» := localCtx
    cleanupPush := cleanupPush
    ownerPush := ownerPush
    admissionPush := admissionPush
    pinnedPush := pinnedPush
    routeLive := routeLive
    ownerLaneRegistered := ownerLaneRegistered
    closedFlag := some closedFlag
    onStopItem := onStopItem
    onStopItemStrict := onStopItemStrict
    commitStop := commitStop
    commitStopOwner := commitStopOwner
    registerCloseSlot := registerCloseSlot
    commitCloseSlotOwner := commitCloseSlotOwner
    cancelStop := cancelStop }, none, wakeSlot, closedFlag, explicitCloseFlag, identity, peerClosedFlag,
    peerResetFlag, writeShutdownFlag, lookahead, readinessHalfClosedFlag, readinessResetFlag⟩)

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
and returns the cleanup result.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitCleanup {α : Type} (t : PinnedTask α) : Task.Async (Except IO.Error Unit) :=
  Task.Task.awaitCleanup (PinnedTask.toImpl t).handle

end PinnedTask

namespace Pinned

/-- **Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def «finally» {α : Type} (body : Pinned α) (fin : Pinned Unit) : Pinned α :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx => do
      let finAsync := Pinned.run fin env
      let start : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete => do
        -- The finalizer's steps share one terminal state: `none` is open, `some false` records a pre-handoff
        -- failure, and `some true` records that the finalizer handed its outcome over. One critical section
        -- makes the first state transition win, so a losing failure cannot account the slot twice; a throw after
        -- handoff — the publication's, not the finalizer's — is rethrown unchanged. These closures are built
        -- first because the token's step-failure handler captures them.
        let terminal ← Std.Mutex.new (none : Option Bool)
        let decided : IO (Option Bool) := terminal.atomically do return (← get)
        let decide : Bool → IO Bool := fun outcome =>
          terminal.atomically do
            match ← get with
            | none => set (some outcome); return true
            | some _ => return false
        -- The finalizer's token carries the step-failure handler, so a throw on its first firing **or** on the
        -- firing that resumes it after a suspension — the deferral a `Pinned.sleep` timer introduces — reports
        -- to the counted slot this start claimed instead of escaping whichever carrier ran that step.
        let fresh ← Task.Cancel.freshCleanup (fun e => do
          if ← decide false then complete (.error e)
          else if (← decided) == some true then throw e)
        let cleanupCtx : Task.Ctx :=
          { cancel := fresh
            resume := env.ownerPush
            routeAt := fun _ => env.ownerPush
            resumeShared := ctx.resumeShared
            resumeSharedAdmission := ctx.resumeSharedAdmission
            ownerStop := ctx.ownerStop
            -- The finalizer's guard reads the opaque firing identity: preserve the lookup so `rebind` derives
            -- the current lane at the index the cleanup item actually fires on, instead of a manual context
            -- that would fall back to writable worker metadata (or refuse because it has no identity).
            ownerState := ctx.ownerState
            ownerWake := some fun _ => env.admissionPush
            executorToken := some env.executorToken
            worker := env.owner
            workerKnown := true
            «local» := env.«local» }
        let item := Task.Item.ofDeferred cleanupCtx (fun c' =>
          finAsync.step (fun r _ => do
            -- The handoff accounts the slot before it publishes; a throw out of `complete` is the terminal
            -- publication's failure, so its handler rethrows rather than reclassifying the outcome.
            if ← decide true then complete r) c')
        match ← env.admissionPush item with
        | .accepted => pure ()
        | .refused  =>
            if ← env.ownerLaneRegistered then
              -- The finalizer's first step was refused because the owner executor closed admission; when this
              -- refusal is handled on the registered owner lane (the stop drain firing the closed settlement),
              -- the finalizer's first step runs inline on that lane under the same cleanup item/token; its own
              -- continuation steps use the connection owner push and the stop drain serves them before
              -- destroying the lane. Off-owner refusal keeps the typed accounting below.
              item.fireWith env.owner
            else
              -- The owner's lane is closed, so the finalizer's first step was not enqueued. The slot this start
              -- claimed must still be accounted, or the cancellation's terminal publication — which requires
              -- every claimed slot to be done — would wait forever: report the owner-unavailable failure
              -- through the finalizer's own completion.
              complete (.error (.userError pinnedFinallyRefusedMessage))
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
committed through the environment's owner-keyed close registration (`env.commitStopOwner`): the commit retires
the registration and places the sole result item on the connection owner's pinned lane, while a refusal means
the stop section already placed the closed item. Nothing is published on the timer's thread, so the cell is
written only by the item that won that arbitration. The calling thread's registered lane decides the wake: a
timer fire on the registered owner lane takes the lane-only no-wake push, and any other thread falls back to
the foreign commit with readiness, broadcast and the installed owner wake; this route adds no wake of its own.

A cancelled sleep retires its timer. The step registers the timer's retirement as a cancellation observer of its
own token before it arms, so a cancellation that wins while the deadline is still queued or wheeled takes the
timer off the wheel instead of leaving it to hold its loop until the deadline. That registration is removed both
when the timer fires and when the timer is retired without firing, and an observer that runs before the arm
returns takes a no-op from the retirement slot, because the token check after the write retires the timer on the
arming thread. The timer's cancellation token is the sleep's own, so a deadline the wheel's driver has already
taken as due is decided by the same token the step observes: the cell takes one of fire and onCancel.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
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
    let some stopId ← env.onStopItemStrict closedItem | k (.error closedError) ctx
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
      -- An accepted commit uses the lane-only no-wake push when its calling thread is registered on the owner
      -- lane and the foreign path with readiness, broadcast and the installed carrier-loop wake otherwise; a
      -- refusal means the stop section already owns the settlement. This route issues no wake of its own.
      let _ ← env.commitStopOwner stopId item
      pure ()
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
    match ← Leaf.watchCancel ctx.cancel retireNow with
    | none =>
        -- The cancellation claimed the sleep before its timer existed, so nothing will arm or park. Retire the
        -- pre-registered close settlement as well: it must not outlive the sleep that can no longer use it.
        env.cancelStop stopId
        pure ()
    | some registration =>
        let unwatch : IO Unit := Leaf.unwatchCancel ctx.cancel registration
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
on the owner's pinned lane, not the spawning step's stealable route, so a sibling carrier cannot fire it; the guard reads the opaque firing identity (`Ctx.currentOwnerLane?`, never the writable `worker`/`workerKnown` pair), refuses unless it names this connection's owner lane, and fails a refused enqueue or off-owner first step through the pinned error channel. The handle records the owner.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def spawn {α : Type} (a : Pinned α) : Pinned (PinnedTask α) :=
  Pinned.ofRun fun env => ⟨fun k ctx => do
    let lane? := ctx.currentOwnerLane?
    if !laneOwns lane? env.executorToken env.owner then
      k (.error (laneRefusal "Pinned.spawn" lane? env.owner)) ctx
    else
      let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error α)))
      let cancel ← Task.Cancel.new
      let cancel := Task.Cancel.withLifecycle cancel env.lifecycle
      let child : Task.Task (Except IO.Error α) := ⟨cell, cancel⟩
      let item := Task.Item.ofIndexed (some cancel) (fun i =>
        if i != env.owner then
          Task.settleCompleted child env.ownerPush (.error (.userError "Pinned.spawn: the connection owner's lane fired the child's first step on a foreign worker index, so the child was not run; spawn from the connection's owner lane and let that lane admit the child"))
        else do
          match env.lifecycle with
          | some lc => lc.noteFirstFire
          | none => pure ()
          (Pinned.run a env).step (fun v ctx' => Task.settleCompleted child ctx'.resume v)
            { ctx.rebind i with cancel := cancel, lifecycle := env.lifecycle, «local» := env.«local» })
      match ← env.admissionPush item with
      | .accepted =>
          match env.lifecycle with
          | some lc => lc.noteSpawn
          | none => pure ()
          k (.ok (PinnedTask.ofHandle child env.owner env.executorToken env.admissionPush env.routeLive)) ctx
      | .refused => k (.error (.userError "Pinned.spawn: the connection owner's executor stopped accepting pinned work before the child's first step was enqueued, so the child was not started; start the child while the owner admits pinned work or handle the refusal through the pinned error channel")) ctx⟩
/-- **Await a child this connection started.** The guard runs before any await: the step's opaque firing-lane
identity (executor token plus normalized worker index, from `Ctx.currentOwnerLane?`) must name both this
connection's owner lane and the child's owner lane, or the await is refused through the pinned error channel.
A same-number caller from another executor is not ownership, an absent identity refuses, and the writable
`worker`/`workerKnown` pair is never consulted. Only an admitted, same-owner step reaches the raw await. A pending child's result commits through
the connection owner's close registration, so it reaches that owner's carrier exactly once and the stop's
closed settlement competes with it in one transition rather than racing it. That commit carries a *deferred*
join delivery and uses the lane-rechecked owner-origin spelling (`env.commitStopOwner`): whichever computation
drains the cell runs the join callback on its own thread, and the commit re-checks the calling thread's
runtime lane registration. A callback on the registered owner lane takes the lane-only no-wake push; a
resolver on another thread — including a foreign requester whose shared inject rebinds this owner context at
the same worker index — is not the registered lane and falls back to the foreign commit with readiness,
broadcast and the installed wake. The rebound context's owner fields never decide origin. Both spellings
retire the same registration and place the same item; the capability/id stays the settlement target.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def await {α : Type} (t : PinnedTask α) : Pinned α :=
  Pinned.ofRun fun env => do
    let impl := PinnedTask.toImpl t
    let lane? ← Task.EAsync.ofAsync stepOwnerLane?
    if laneOwns lane? env.executorToken env.owner &&
        laneOwns lane? impl.executorToken impl.owner then
      ⟨fun k ctx => do
            let ctxLocal : Task.Ctx := { ctx with «local» := env.«local» }
            match ← impl.handle.cell.value? with
            | some v => k v ctxLocal
            | none =>
                -- The child's cell is not resolved. Two settlements exist: the child's own result and the
                -- closed error the close path holds. The registration and the child's commit are one
                -- shared-cell transition (`commitStopOwner`, lane-rechecked with a foreign fallback): the child
                -- retires the registration and queues its result only while the close is unpublished; once the
                -- close has published it queues nothing
                -- and the stop section queues the closed settlement itself. Exactly one item reaches the
                -- owner's carrier, and the loser queues no duplicate.
                let resultItem (r : Except IO.Error α) : Task.Item :=
                  Task.Item.ofDeferred ctxLocal fun ctx'' => k r ctx''
                let closedItem : Task.Item :=
                  Task.Item.ofDeferred ctxLocal fun ctx'' => k (.error closedError) ctx''
                match ← env.onStopItemStrict closedItem with
                | some id =>
                    Task.Join.onReady impl.handle.cell ctxLocal fun r _ => do
                      -- A join delivery is made by whichever resolver drains the cell, on whatever thread fires
                      -- the rebound item. The commit re-checks the calling thread's runtime lane registration:
                      -- a callback running on the registered owner lane takes the lane-only no-wake push, while
                      -- a resolver on any other thread — including a foreign requester's shared inject, whose
                      -- rebound context names the waiter's lane at the firing index — falls back to the foreign
                      -- commit with readiness, broadcast and the installed wake. The rebound context's owner
                      -- fields never decide origin. The registration/id remains the settlement target either way.
                      let admission ← env.commitStopOwner id (resultItem r)
                      match admission with
                      | .accepted => pure ()
                      | .refused  => pure ()
                | none =>
                    -- The close already took its registrations, so the child's commit would be refused too.
                    -- Settle the await closed as the pinned effect's value on this carrier: the error travels
                    -- through the step's own continuation, where an enclosing `Pinned.handle` recovers it,
                    -- rather than as a thrown IO exception that would end the carrier before its final drain.
                    k (.error closedError) ctxLocal⟩
    else
      throw (laneRefusal "Pinned.await" lane? env.owner)

/-- **Cancel a child on its owner.** The current step's opaque firing-lane identity must name both the
connection's owner lane and the child's owner lane, comparing the executor token and the normalized worker
index; equal worker numbers from different executors are not ownership, and an absent identity refuses. The cancellation
is enqueued on the owner's route rather than written to owner-local state from the cancelling step; the item's
action runs on the child's carrier and begins cancellation. Enqueuing is not settlement: if this request wins,
the handle's cell is resolved with `e` only after registered cleanup reaches terminal; a losing request does not
replace the winner's result. The step that enqueues the item returns first.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def cancel {α : Type} (t : PinnedTask α) (e : IO.Error) : Pinned Unit :=
  Pinned.ofRun fun env => do
    let impl := PinnedTask.toImpl t
    let lane? ← Task.EAsync.ofAsync stepOwnerLane?
    if laneOwns lane? env.executorToken env.owner &&
        laneOwns lane? impl.executorToken impl.owner then
      let push ← Task.EAsync.ofAsync Task.Async.push
      let settle ← Task.EAsync.ofAsync Task.Async.resumeShared
      monadLift (push (Task.Item.ofAction
        (Task.Task.cancel impl.handle settle (Except.error e))))
    else
      throw (laneRefusal "Pinned.cancel" lane? env.owner)

/-- **Request cancellation of a pinned task through its owner route.** A pending target's request is enqueued on
the captured target-owner lane, including when the requester is on another executor; the caller does not write
owner-local state. For that request, `.ok ()` means admitted/enqueued, not settled. With a live route, a
completed or already cancelling target returns `.ok ()` without another enqueue; an unavailable owner route
returns `.error` even if the target is already terminal, and so does a route whose executor refuses the enqueue
because its close raced the `routeLive` read: `.ok ()` is only answered for a request whose item the lane took.
The cross-executor public guarantee covers a detached requester and one target-owner `Pinned.await` waiter; it
does not establish behavior for multiple or arbitrary concurrent owner-side waiters. The same-executor non-owner
route remains available.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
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
                k (.error (.userError pinnedCancelSharedNoAdmissionMessage)) ctx
    else
      k (.error (.userError pinnedCancelSharedNoRouteMessage)) ctx⟩

/-- **Hand a child's completion to the shared side.** The returned computation may be run by any carrier; the
child itself keeps running on its owner, and its `Except` outcome travels unchanged.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def detach {α : Type} (t : PinnedTask α) : Shared (Except IO.Error α) :=
  Shared.ofAsync (Task.Async.await (PinnedTask.toImpl t).handle)

/-- **Rejoin a shared computation as pinned work.** The `Except` is preserved: a shared failure becomes the
pinned step's failure, and the shared computation itself still runs wherever it runs. No owner check is imposed
here — this is a crossing — but the continuation is handed to the connection owner's pinned lane through the
connection's foreign-safe enqueue, carrying this step's token and ambient context, so the rest of the pinned
computation resumes on the connection's carrier and a cancelled waiter's continuation is skipped before it
runs.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def awaitShared {α : Type} (s : Shared (Except IO.Error α)) : Pinned α :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx =>
      let ctxLocal : Task.Ctx := { ctx with «local» := env.«local» }
      (Shared.toAsync s).step
        (fun r _ => env.cleanupPush (Task.Item.ofDeferred ctxLocal fun ctx'' => k r ctx'')) ctxLocal⟩

/-- **How a placement on a chosen worker's pinned lane behaves when that lane refuses the enqueue.** -/
inductive PlacementPolicy where
  /-- Fail loudly with a typed error when the target lane refuses. The default. -/
  | strict
  /-- On a refused lane placement, enqueue the body through the calling step's shared route instead. -/
  | rerouteShared

/-- **Run this body on worker `worker`'s pinned lane, resume here.**

The body's first step is enqueued on worker `worker`'s pinned lane of the handler's own executor, resolved the
way the executor resolves its own lanes (modulo the carrier count). The body runs there as a lane task; its
later steps follow the route table at the worker that fires them, as every runtime step's do. When the body
settles with `r : Except IO.Error α`, the calling step resumes exactly once on the connection owner's lane with
`r`. That resumption follows `Pinned.awaitShared`'s owner-lane contract and uses the ordinary admitted-lane close
registration (`onStopItem`/`commitStopOwner`) rather than the strict post-close registration of
`Pinned.await`/`Pinned.sleep`: once the close is published, an admitted-lane registration is retained, so a close
that wins settles the caller once with the typed closed error on the returned `Except`, and the losing completion
enqueues nothing. The outcome and refusal commits re-check the calling thread's lane registration, taking the
lane-only no-wake push on the registered owner lane and the foreign fallback elsewhere.

Under the default `strict` policy a refused lane placement raises a typed `IO.Error.userError` naming
`Pinned.placeOn` through the pinned error channel (catchable with `Pinned.handle`), the body's step is never
enqueued and never runs, and the calling step continues on its own carrier; one first-wins settlement arbitrates
the refusal with the close. Under `rerouteShared` the same body item is enqueued through the calling step's
shared route (`ctx.resumeShared`) instead, so the placement is forfeited visibly and the body runs wherever that
delivery takes it.

The verb takes no executor: it targets the executor the connection's route was constructed on, and it never
consults the writable `worker`/`workerKnown` metadata pair. A mailbox-to-lane source variant is not offered.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def placeOn {α : Type} (worker : Nat) (policy : PlacementPolicy := .strict)
    (body : Task.EAsync IO.Error α) : Pinned (Except IO.Error α) :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx => do
      let ctxLocal : Task.Ctx := { ctx with «local» := env.«local» }
      -- One first-wins cell shared by the three settlements of this call — the close's closed item, the body's
      -- outcome and the strict arm's refusal — so exactly one of them calls `k` on any interleaving.
      let settled ← AtomicUInt64.new 0
      let claim : IO Bool := do
        return (← AtomicUInt64.fetchAddRelaxed settled 1) == 0
      let resultItem (r : Except IO.Error α) : Task.Item :=
        Task.Item.ofDeferred ctxLocal fun ctx'' => do
          if ← claim then k (.ok r) ctx'' else pure ()
      let closedItem : Task.Item :=
        Task.Item.ofDeferred ctxLocal fun ctx'' => do
          if ← claim then k (.ok (.error closedError)) ctx'' else pure ()
      match ← env.onStopItem closedItem with
      | none =>
          -- The close already took its registrations, so no stop settlement can be installed. No body has been
          -- enqueued yet; settle closed on this carrier as the verb's value.
          if ← claim then k (.ok (.error closedError)) ctxLocal else pure ()
      | some stopId =>
          let bodyCancel ← Task.Cancel.new
          -- The first step is a root item, so its action reads the firing worker's route and rebinds at the
          -- firing index: the body's first step names the lane that fires it, and its later steps follow the
          -- route table at the worker that fires them rather than a captured caller route.
          let bodyItem : Task.Item :=
            Task.Item.ofIndexed (some bodyCancel) (fun i =>
              body.step (fun r _ => do
                -- The body's outcome publishes through the lane-rechecked owner-origin commit on the one-shot
                -- stop registration: accepted retires the registration and queues the result on the owner's
                -- lane (lane-only and no-wake on the registered owner lane, foreign fallback with wake
                -- elsewhere); refused means the close took the registration and already queued the closed
                -- settlement.
                let _ ← env.commitStopOwner stopId (resultItem r)
                pure ())
                ({ ctx.rebind i with cancel := bodyCancel, lifecycle := env.lifecycle, «local» := env.«local» }))
          match ← env.pinnedPush worker bodyItem with
          | .accepted => pure ()
          | .refused =>
              match policy with
              | .strict =>
                  let refusalError : IO.Error :=
                    .userError (placeOnRefusedMessage worker)
                  let refusalItem : Task.Item :=
                    Task.Item.ofDeferred ctxLocal fun ctx'' => do
                      if ← claim then k (.error refusalError) ctx'' else pure ()
                  -- The commit transition is the one-shot retirement: accepted retires the registration and
                  -- queues the refusal item with the lane recheck choosing the no-wake owner push or the
                  -- foreign fallback; refused means the stop took the registration, so this arm publishes
                  -- nothing and the stop's closed item settles the step. The refusal itself is thrown inline on
                  -- this carrier, and the shared cell keeps the queued item from settling twice.
                  match ← env.commitStopOwner stopId refusalItem with
                  | .accepted =>
                      if ← claim then k (.error refusalError) ctxLocal else pure ()
                  | .refused => pure ()
              | .rerouteShared =>
                  let _ ← ctx.resumeShared bodyItem
                  pure ()⟩

/-- **Lift a synchronous `IO` action on the connection's owner lane.** The action runs inline on the carrier
executing the step, with no stop registration, timer, task item or await: its value is returned on the pinned
channel, and a raised `IO.Error` fails that channel so `Pinned.handle` can catch it. Before the action runs, the
step's opaque firing-lane identity must name the environment's owner lane (the executor token and normalized
worker index together; an absent identity is foreign), or the lift is refused through the pinned error channel
naming `Pinned.liftIO`. A stopped owner route refuses next with the pinned closed error, and an explicitly closed
connection refuses next with `Io.connClosedError`; a connectionless environment checks only the owner route. The
action cannot be cancelled or preempted while it runs, so a blocking action stalls its owner carrier.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def liftIO {α : Type} (act : IO α) : Pinned α :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx => do
      let lane? := ctx.currentOwnerLane?
      if !laneOwns lane? env.executorToken env.owner then
        k (.error (laneRefusal "Pinned.liftIO" lane? env.owner)) ctx
      else if !(← env.routeLive) then
        k (.error closedError) ctx
      else
        let closed ←
          match env.closedFlag with
          | none => pure false
          | some flag => PinnedConn.atomicClosedRead flag
        if closed then
          k (.error connClosedError) ctx
        else do
          let r ← try pure (.ok (← act)) catch e => pure (.error e)
          k r ctx⟩

/-- **Run an arbitrary runtime task on the caller's owner lane.** The task is started with a fresh operation token
on a context derived from the calling step: the operation's owner-lane routes are the connection's cleanup and
admission pushes, its worker metadata names the owner lane, and the step's owner state, owner stop capability,
executor token and local context are preserved. Before the task runs, the calling step's opaque firing-lane
identity must name the environment's owner lane, a stopped owner route refuses with the pinned closed error, and
an explicitly closed connection refuses with `Io.connClosedError`.

The call registers a closed settlement with `env.onStopItem` before the task starts, so the owner executor's close
places one settlement on the calling step's own continuation. If the registration is refused (the close already
took its registrations), the step settles closed inline and the task never runs. The outer token's cancellation is
observed through `Task.Cancel.watch` before the task starts: when the token is already cancelled the stop
registration is retired and the step settles cancelled inline; when the token is cancelled later, the watcher
cancels the operation token and settles cancelled through the same first-wins settlement path, committing its
item through `env.commitStopOwner`. The settled outcome is first published in a shared slot so a close that takes
the registration in the same transition delivers it rather than a spurious closed error; one first-wins claim
ensures exactly one settlement invokes the continuation. A synchronous throw from the task's first step is caught
and settles as that error rather than escaping the carrier. The settlement item is built from the calling step's
context, so a cancellation that has already set the outer token may cause the executor to skip the item, in which
case the enclosing cancellation terminal owns the step.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def awaitTask {α : Type} (a : Task.Async α) : Pinned α :=
  Pinned.ofRun fun env => do
    let lane? ← Task.EAsync.ofAsync stepOwnerLane?
    if !laneOwns lane? env.executorToken env.owner then
      throw (laneRefusal "Pinned.awaitTask" lane? env.owner)
    let live ← monadLift env.routeLive
    if !live then throw closedError
    let closed ← monadLift (show IO Bool from
      match env.closedFlag with
      | none => pure false
      | some flag => PinnedConn.atomicClosedRead flag)
    if closed then throw connClosedError
    ⟨fun k ctx => do
      let ctxLocal : Task.Ctx := { ctx with «local» := env.«local» }
      let settled ← AtomicUInt64.new 0
      let claim : IO Bool := do
        return (← AtomicUInt64.fetchAddRelaxed settled 1) == 0
      let produced ← Std.Mutex.new (none : Option (Except IO.Error α))
      let publish (r : Except IO.Error α) : IO Unit :=
        produced.atomically do
          match ← get with
          | none => set (some r)
          | some _ => pure ()
      let delivered : Except IO.Error α → Task.Ctx → IO Unit := fun r ctx' => do
        if ← claim then k r ctx' else pure ()
      let closedItem : Task.Item :=
        Task.Item.ofDeferred ctxLocal fun ctx' => do
          let outcome ← produced.atomically do pure (← get)
          match outcome with
          | some r => delivered r ctx'
          | none => delivered (.error closedError) ctx'
      match ← env.onStopItem closedItem with
      | none =>
          if ← claim then k (.error closedError) ctxLocal else pure ()
      | some stopId =>
          let opCancel ← Task.Cancel.new
          let watchRef ← Std.Mutex.new (none : Option Nat)
          let clearWatch : IO Unit := do
            let id? : Option Nat ← watchRef.atomically do
              let cur ← get
              set (none : Option Nat)
              return cur
            match id? with
            | some id => Task.Cancel.unwatch ctx.cancel id
            | none => pure ()
          let settle (r : Except IO.Error α) : IO Unit := do
            publish r
            clearWatch
            let item : Task.Item :=
              Task.Item.ofDeferred ctxLocal fun ctx'' => delivered r ctx''
            let _ ← env.commitStopOwner stopId item
            pure ()
          let cancelWatcher : IO Unit := do
            try
              Task.Cancel.cancel opCancel
            catch _ => pure ()
            settle (.error cancelledError)
          match ← Task.Cancel.watch ctx.cancel cancelWatcher with
          | none =>
              -- The outer token was already cancelled; the watcher ran inline and may have committed the
              -- cancellation item. Retire the stop registration and settle cancelled on this carrier, with
              -- the first-wins claim deciding which path reaches the continuation.
              env.cancelStop stopId
              if ← claim then k (.error cancelledError) ctxLocal else pure ()
          | some id =>
              watchRef.atomically do set (some id)
              if ← Task.Cancel.isSet opCancel then
                pure ()
              else
                let opCtx : Task.Ctx :=
                  { ctxLocal with
                    cancel := opCancel
                    resume := env.cleanupPush
                    routeAt := fun _ => env.cleanupPush
                    resumeShared := env.cleanupPush
                    resumeSharedAdmission := some env.admissionPush
                    ownerWake := some fun _ => env.admissionPush
                    worker := env.owner
                    workerKnown := true
                    «local» := env.«local» }
                try
                  a.step (fun v _ => settle (.ok v)) opCtx
                catch e =>
                  settle (.error e)⟩

end Pinned

/-- **The `ConnectedStream` shape for a pinned connection.** Same field names and outcome shapes as
`ConnectedStream`, but typed over `Pinned` instead of `Task.EAsync ε`: the error channel is fixed at the pinned
channel, `IO.Error`, because `Pinned`'s representation fixes it (`Pinned.run : PinnedEnv →
Task.EAsync IO.Error α`), so a second type parameter could never vary.

`recv?`, when present, is the stop-raced receive of the route: its field shape carries no stop handle, clock or
deadline because the pinned route's stop is the owner executor's close arbitration, not a caller-supplied stop
handle; its outcome contract matches `Conn.recv?`'s — outer `none` is the stop winner (the owner executor's
close), `some none` is end of stream, `some (some bytes)` is data, and a read failure travels on the pinned
`IO.Error` channel. `none` means the carrier offers no stop-raced read, so there is no field to call and nothing
is refused here; `PinnedConn.stream` wires `PinnedConn.recv?` into the field. `PinnedConn.recvTimeout` remains a
direct `PinnedConn` operation, and the twin reader deliberately offers no cancelable read.

Every field is a connection-bound pinned operation, so it keeps that operation's owner-lane boundary: a step
that is not the connection's owner is refused through the landed `laneRefusal` two-case guard before the socket
is touched, and no field adds a refusal rule or a crossing to the shared side.

The optional `finish?` field adds a write-side half-close with the same shape and outcome contract as
`ConnectedStream.finish?`: when admitted it is idempotent after success, orders after already-accepted writes, completes on carrier or engine acceptance rather than peer acknowledgement, leaves the read side and the handle open, refuses after termination with its typed carrier error, and never closes the carrier.
`PinnedStream.finish` reports `.unsupported` when the field is absent; a finish-incapable carrier through `Pipe.connectedStream` keeps
the field and reports its typed `IO.Error` (such as `connFinishUnsupportedError`) as `.stream`, not `.unsupported`; a capability refusal leaves the connection unchanged, so ordinary I/O remains subject to that descriptor's direction.
`close` remains the full release. -/
structure PinnedStream (α : Type) where
  /-- Receive up to a requested number of bytes; `none` is end of stream, which is not a failure. -/
  read : α → UInt64 → Pinned (Option ByteArray)
  /-- **Stop-raced receive**, when the carrier offers one: the caller supplies only the request size, because
  the pinned route's stop is the owner executor's close arbitration rather than a stop handle. The outcome is
  `PinnedConn.recv?`'s: outer `none` is the stop winner, `some none` is end of stream, `some (some bytes)` is
  data, and a read failure travels on the pinned `IO.Error` channel. `none` means the carrier offers no
  stop-raced read. -/
  recv? : Option (α → UInt64 → Pinned (Option (Option ByteArray))) := none
  /-- Send one buffer and report the whole buffer's size (`bytes.size`): `write` reports the whole buffer
  because native TCP writes are unbuffered. -/
  write : α → ByteArray → Pinned Nat
  /-- Flush the connection; the pinned route has no buffered writes to flush, so this completes with no
  socket operation. -/
  flush : α → Pinned Unit
  /-- Close the connection's socket. -/
  close : α → Pinned Unit
  /-- **The optional write-side half-close.** `none` means the carrier has no finish capability and `PinnedStream.finish` reports `.error .unsupported`; a present field whose carrier
  refuses its capability check reports that typed `IO.Error` (for example `connFinishUnsupportedError`) as
  `.stream`. When present, the operation submits or completes the carrier's write-side shutdown after already-accepted writes in order, completes when the carrier or engine
  accepts the shutdown rather than when the peer acknowledges it, and on an admitted finish leaves the read side and the handle open; a capability refusal leaves the connection unchanged, so ordinary I/O remains subject to that descriptor's direction.
  It refuses after termination (reset, STOP_SENDING, close or idle timeout) with the carrier's own typed
  `IO.Error`, and it is idempotent after success: repeating it performs no second carrier operation. It is not
  a QUIC-specific, reset, STOP_SENDING or connection-close API; `close` remains the full release. -/
  finish? : Option (α → Pinned Unit) := none

/-- **Typed pinned finish (write-side half-close).** With no `finish?` field it reports
`.error .unsupported`; otherwise it runs the carrier's pinned finish in the same environment and reports its
`IO.Error` as `.error (.stream e)` — including a carrier's typed capability refusal such as a finish-incapable
connection's `connFinishUnsupportedError` — preserving the carrier's failure without throwing out of this helper.
It never calls `close` and never closes the carrier: idempotence, ordering after accepted writes and read-side preservation are the carrier's obligations.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def PinnedStream.finish {α : Type} (s : PinnedStream α) (carrier : α) :
    Pinned (Except (LeanIn.Net.FinishError IO.Error) Unit) :=
  match s.finish? with
  | none => Pinned.ret (.error .unsupported)
  | some finish =>
      Pinned.ofRun fun env =>
        ⟨fun k ctx => (Pinned.run (finish carrier) env).step (fun r ctx' =>
          k (.ok (match r with
            | .ok ()   => .ok ()
            | .error e => .error (.stream e))) ctx') ctx⟩

/-- Per-call controls for `PinnedConn.recvWith?`. -/
structure PinnedRecvControls where
  /-- The maximum number of bytes requested from the connection for this call. -/
  size : UInt64 := 65536
  /-- Optional per-call deadline. `none` arms no receive timer; with a swept clock the stall bound is used, and
  with a scheduled clock the timer is armed through the supplied clock. -/
  deadline : Option Std.Time.Millisecond.Offset := none
  /-- Optional caller-owned stop arm, observed on both its token and its cell. -/
  stop : Option (Task.Task Unit) := none

namespace PinnedConn

/-- The raw socket behind a pinned connection, for this file's operations. -/
private def raw (pc : PinnedConn) : Conn := (PinnedConn.toImpl pc).conn

/-- The environment the handler runs with, which names the connection's owner. -/
private def envOf (pc : PinnedConn) : PinnedEnv := (PinnedConn.toImpl pc).env

/-- The fired owner-lane context bound for the body of one pinned-body route run, when present. -/
private def boundCtx? (pc : PinnedConn) : Option Task.Ctx := (PinnedConn.toImpl pc).boundCtx

/-- Whether two pinned connections name the same connection episode: equal private identity tokens, regardless
of which per-run owner-lane context binding each carries. -/
private def sameIdentity (a b : PinnedConn) : Bool :=
  (PinnedConn.toImpl a).identity == (PinnedConn.toImpl b).identity

/-- The same pinned connection with a per-run owner-lane context bound, or its binding cleared. Private: only
the pinned-body route binds one, for the `PinnedConn` it hands its body at its first step. -/
private def withBoundCtx (pc : PinnedConn) (ctx? : Option Task.Ctx) : PinnedConn :=
  let impl := PinnedConn.toImpl pc
  (PinnedConn.spec).ofImpl { impl with boundCtx := ctx? }

/-- Whether this pinned connection's close has succeeded, read from its closed flag. -/
private def isClosed (pc : PinnedConn) : IO Bool :=
  atomicClosedRead (PinnedConn.toImpl pc).closedFlag

/-- Record that this pinned connection's close succeeded. -/
private def markClosed (pc : PinnedConn) : IO Unit := do
  AtomicUInt64.storeRelease (PinnedConn.toImpl pc).closedFlag 1

/-- Whether this connection was explicitly closed through `PinnedConn.close`, read from its connection-private
explicit-close flag. Owner stop and route teardown leave it unset. -/
private def isExplicitlyClosed (pc : PinnedConn) : IO Bool :=
  atomicClosedRead (PinnedConn.toImpl pc).explicitCloseFlag

/-- Record that this connection was explicitly closed through `PinnedConn.close`. -/
private def markExplicitClosed (pc : PinnedConn) : IO Unit := do
  AtomicUInt64.storeRelease (PinnedConn.toImpl pc).explicitCloseFlag 1

/-- Record a clean end of stream surfaced by a `PinnedConn` receive surface as the readiness half-close
observation. -/
private def markReadinessHalfClosed (pc : PinnedConn) : IO Unit := do
  markFlag (PinnedConn.toImpl pc).readinessHalfClosedFlag

/-- Whether a carrier error message names a connection reset. The transport error channel carries no errno
constructor, so the libuv name and its platform message wording are matched as substrings. -/
private def isConnectionResetMessage (msg : String) : Bool :=
  (msg.splitOn "ECONNRESET").length > 1 ||
  (msg.splitOn "connection reset").length > 1 ||
  (msg.splitOn "Connection reset").length > 1

/-- Record a reset-class `.io` failure surfaced by a `PinnedConn` receive surface as the readiness reset
observation; other messages leave the readiness flags unchanged. -/
private def noteReadinessIoFailure (pc : PinnedConn) (msg : String) : IO Unit := do
  if isConnectionResetMessage msg then
    markFlag (PinnedConn.toImpl pc).readinessResetFlag

/-- The native owner-buffered take's read-size clamp: zero or beyond 65536 means 65536 bytes. -/
private def lookaheadSizeClamp (size : UInt64) : Nat :=
  if size == 0 || size > 65536 then 65536 else size.toNat

/-- Whether the connection's lookahead buffer holds any pending byte. -/
private def hasLookahead (pc : PinnedConn) : IO Bool := do
  return !((← (PinnedConn.toImpl pc).lookahead.get).isEmpty)

/-- Take up to `size` pending bytes from the connection's lookahead in stream order, keeping the remainder in
the lookahead and answering `none` when it is empty. -/
private def takeLookahead (pc : PinnedConn) (size : UInt64) : IO (Option ByteArray) := do
  let cell := (PinnedConn.toImpl pc).lookahead
  let bytes ← cell.get
  if bytes.isEmpty then
    pure none
  else
    let n := min (lookaheadSizeClamp size) bytes.size
    let taken := bytes.extract 0 n
    cell.set (bytes.extract n bytes.size)
    pure (some taken)

/-- Append bytes to the connection's lookahead, preserving arrival order. -/
private def stashLookahead (pc : PinnedConn) (bytes : ByteArray) : IO Unit := do
  if bytes.isEmpty then
    pure ()
  else
    let cell := (PinnedConn.toImpl pc).lookahead
    let old ← cell.get
    cell.set (if old.isEmpty then bytes else old ++ bytes)

/-- **Refuse unless this step is the connection's owner.** The step's opaque firing-lane identity must name the
owner lane the connection's serving route recorded — executor token and normalized worker index together — and
an absent identity refuses. The writable `worker`/`workerKnown` pair is never consulted. Every connection-bound
operation checks this before it touches the socket, so a stray continuation cannot start a read, a send or a
close on the wrong carrier. -/
private def requireOwner (pc : PinnedConn) (what : String) : Task.EAsync IO.Error Unit := do
  let lane? ← Task.EAsync.ofAsync stepOwnerLane?
  let env := PinnedConn.envOf pc
  if laneOwns lane? env.executorToken env.owner then pure ()
  else throw (laneRefusal what lane? env.owner)

/-- **Lift a synchronous `IO` action into the current pinned step on its owner lane.** The action runs inline on
the carrier executing the step with no stop registration, no `Task.Item`, no fresh mutex or condition variable, and
no commit or await; its value is the result, and a raised `IO.Error` fails the pinned channel so `Pinned.handle`
can catch it. Before the action runs, the step's opaque firing-lane identity must own the ambient environment (the
executor token and normalized worker together, with an absent identity treated as foreign); a lane refusal is
reported first, naming `PinnedConn.liftIO`. A stopped owner route refuses next with the pinned closed error, and an
explicitly closed connection refuses next with `Io.connClosedError`; a connectionless `Pinned.start` environment
has no connection close and checks only the owner route. A lifted action cannot be cancelled or preempted while it
is running, so an action that blocks stalls its owner carrier.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def liftIO {α : Type} (act : IO α) : Pinned α :=
  Pinned.ofRun fun env =>
    ⟨fun k ctx => do
      let lane? := ctx.currentOwnerLane?
      if !laneOwns lane? env.executorToken env.owner then
        k (.error (laneRefusal "PinnedConn.liftIO" lane? env.owner)) ctx
      else if !(← env.routeLive) then
        k (.error closedError) ctx
      else
        let closed ←
          match env.closedFlag with
          | none => pure false
          | some flag => PinnedConn.atomicClosedRead flag
        if closed then
          k (.error connClosedError) ctx
        else do
          let r ← try pure (.ok (← act)) catch e => pure (.error e)
          k r ctx⟩

/-- **Attach one retained wake registration to this pinned connection's owner lane.** Validates that the calling
pinned step's opaque firing-lane identity owns this connection (`laneOwns` against the connection's `PinnedEnv`
token and worker) and reports `.refused .wrongOwner` rather than throwing when it does not. When the owner's
executor has stopped (`PinnedEnv.routeLive`), refuses `.stopped`; when a live registration is already attached,
refuses `.alreadyAttached`. Otherwise returns `.attached` with a fresh opaque `WakeRegistration` of route kind
`.pinned`, owner worker `some env.owner`, and matching executor token; its strict owner push is the connection's
foreign-safe `env.admissionPush`, so a prompt is accepted onto the owner lane and a stopped executor reports
`.refused` with no shared fallback. `WakeRegistration.close` clears this connection's live slot only while it
still holds the registration's id, so a fresh attach after detach succeeds and a stale registration's prompt is
refused. **Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def attachWake (pc : PinnedConn) : Pinned WakeAttachResult :=
  Pinned.ofRun fun _ => do
    let lane? ← Task.EAsync.ofAsync stepOwnerLane?
    let env := PinnedConn.envOf pc
    if !laneOwns lane? env.executorToken env.owner then
      pure (.refused .wrongOwner)
    else
      let live ← monadLift env.routeLive
      if !live then
        pure (.refused .stopped)
      else
        let impl := PinnedConn.toImpl pc
        let closed ← monadLift (AtomicUInt64.new 0)
        let make (id : Nat) : WakeRegistration :=
          WakeRegistration.mkImpl {
            id := id
            kind := .pinned
            worker? := some env.owner
            token? := some env.executorToken
            pushCore := env.admissionPush
            closed := closed
            onClose := fun rid => WakeSlot.detach impl.wakeSlot rid }
        match ← monadLift (WakeSlot.attach impl.wakeSlot make) with
        | some reg => pure (.attached reg)
        | none => pure (.refused .alreadyAttached)

/-- The strictly lock-free eager-receive gate: the owner route is live and the connection's explicit close flag
is unset; when a calling context is observed (`ctx?`), its cancellation token must be unset too. It reads only
atomic values and never touches a lock, registry or the connection's read state. -/
private def eagerRecvGateOpen (pc : PinnedConn) (env : PinnedEnv) (ctx? : Option Task.Ctx) : IO Bool := do
  if !(← env.routeLive) then return false
  if ← PinnedConn.isClosed pc then return false
  match ctx? with
  | some ctx =>
      if ← Task.Cancel.isSet ctx.cancel then return false
  | none => pure ()
  return true

/-- Receive up to `size` bytes on the connection, pinned. `none` is end of stream, which is not a failure.
When the connection's lookahead holds pending bytes and the eager gate is open, the lookahead is drained first
in stream order and settled inline without a native read; otherwise the native receive runs unchanged. A clean
end of stream records the readiness half-close flag and a reset-class failure records the readiness reset flag.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recv (pc : PinnedConn) (size : UInt64 := 65536) : Pinned (Option ByteArray) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.recv"
    ⟨fun k ctx => do
      if ← eagerRecvGateOpen pc env none then
        match ← takeLookahead pc size with
        | some bytes => return (← k (.ok (some bytes)) ctx)
        | none => pure ()
      else pure ()
      (Io.recv (PinnedConn.raw pc) size).step
        (fun r ctx' => do
          match r with
          | .ok none => markReadinessHalfClosed pc
          | .error e => noteReadinessIoFailure pc (toString e)
          | _ => pure ()
          k r ctx') ctx⟩

/-- One non-consuming readiness snapshot of a pinned connection's lookahead and connection flags, without
attempting a native buffered take. The `closed` field reads the connection-private explicit-close flag, not the
route/teardown closed flag. -/
private def readinessSnapshot (pc : PinnedConn) : IO PinnedConnReadiness := do
  let impl := PinnedConn.toImpl pc
  let look ← impl.lookahead.get
  let closed ← atomicClosedRead impl.explicitCloseFlag
  let writeShutdown ← atomicFlagRead impl.writeShutdownFlag
  let peerHalfClosed ← atomicFlagRead impl.readinessHalfClosedFlag
  let peerReset ← atomicFlagRead impl.readinessResetFlag
  pure { readable := !look.isEmpty, pendingBytes := look.size, peerHalfClosed := peerHalfClosed,
         peerReset := peerReset, closed := closed, writeShutdown := writeShutdown }

/-- The immediate non-consuming readiness observation shared by `PinnedConn.observeReadiness` and
`PinnedConn.readinessAsync`: when the lookahead is empty and `eagerRecvGateOpen` holds, attempt one synchronous
owner-lane buffered take and move any bytes into the connection-private lookahead, or record a repeatable end of
stream as the readiness half-close observation; then read the flags. No read is submitted and no blocking
operation, timer, mutex or condition variable is used. -/
private def readinessNow (pc : PinnedConn) (env : PinnedEnv) (size : UInt64)
    (ctx? : Option Task.Ctx) : IO PinnedConnReadiness := do
  if !(← hasLookahead pc) then
    if ← eagerRecvGateOpen pc env ctx? then
      match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
      | .data bytes => stashLookahead pc bytes
      | .eof => markFlag (PinnedConn.toImpl pc).readinessHalfClosedFlag
      | .declined => pure ()
  readinessSnapshot pc

/-- **The stop-raced receive, pinned.** One read submitted through `Io.recvRaw`, raced against the owner
executor's close on the ordinary admitted-lane `PinnedEnv.onStopItem`/`commitStopOwner` registration this operation
shares with `PinnedConn.awaitLeaf` and `Pinned.placeOn` (retaining an admitted-lane post-stop registration),
rather than the strict post-close registration (`onStopItemStrict`/`registerStrict`) that `Pinned.sleep` and
`Pinned.await` use to answer closed inline once the close is published. The outcome contract matches unpinned
`Conn.recv?`: outer `none`
is the stop winner (here the owner executor's close), `some none` is end of stream, `some (some bytes)` is data,
and the read's `IO.Error` travels the pinned error channel, catchable with `Pinned.handle`. A `some none` end of
stream records the readiness half-close flag and a reset-class failure records the readiness reset flag; an outer
`none` stop outcome records neither.

When the owner route is live, the explicit close flag is unset and the calling context's cancellation token is
unset, the owner-lane path first attempts one synchronous take of already-buffered bytes or repeatable end of
stream: `.ok (some (some bytes))` data and `.ok (some none)` end of stream settle inline in this step with no
`Join` cell, stop registration, read submission or pinned-lane item. A declined take (no buffered bytes and no
end of stream, a queued, pending, ticketed or delivered read, a failed read, or any guard), a closed or
cancelled gate, and a stop winner run the existing `Join`/`onStopItem`/`Io.recvRaw` path below unchanged.

The closed settlement item is registered before the read is submitted and before the step can park, so there is
no window in which a close can fire without taking the registration; a refused registration means the close
already took its registrations, so the stop outcome is returned inline without submitting a read. The read's
completion commits its result item through the same registration, first-wins against the close in one
transition; a refused commit means the close already owns the settlement, and the read's result is dropped. The
parked cell is stateful, so a completion landing between the arm and the park is read rather than lost — there
is no lost-wake window in either order.

**The abandoned-read caveat.** In `Conn.recv?`'s class: a stop winner leaves the underlying read in flight,
because the raw read registration has no stop-to-cancellation observer and the close does not withdraw it; when
that read later completes, its bytes are consumed from the socket into an outcome nobody observes — dropped.
The read registration's own outcome is refused by the one-shot commit because the close already placed the
closed settlement.

The connection's native read layer holds a single read slot, and registrations on it are ticketed: registering
another raw read never replaces this read's registration, but admitting a fresh read — another `recv?` or
`recv` call, or a new race with a fresh connection read arm — retickets the read slot to the newer read. Bytes,
end of stream and socket errors arriving after that admission are delivered to the newest read, and the older
parked read never completes; its raw registration stays live in the ticketed registry until the connection
closes, since no withdrawal verb exists, and repeated un-withdrawn reads accumulate in the context's overflow
pool (4096 entries) with the connection's entries. Without a newer read the parked read stays the current ticket
and the next bytes, end of stream or error complete it, with its outcome dropped when the stop already won. A
queued socket-error event closes the connection even when its ticket was already superseded.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recv? (pc : PinnedConn) (size : UInt64 := 65536) : Pinned (Option (Option ByteArray)) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.recv?"
    ⟨fun k ctx => do
      if ← eagerRecvGateOpen pc env (some ctx) then
        match ← takeLookahead pc size with
        | some bytes => return (← k (.ok (some (some bytes))) ctx)
        | none =>
          match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
          | .data bytes => return (← k (.ok (some (some bytes))) ctx)
          | .eof => do
              markReadinessHalfClosed pc
              return (← k (.ok (some none)) ctx)
          | .declined => pure ()
      else pure ()
      let cell ← (Task.Join.new : IO (Task.Join (Except IO.Error (Option (Option ByteArray)))))
      -- The closed settlement is registered before the read is submitted and before this step can park: the
      -- stop section places the closed item on the owner's lane, which publishes the stop outcome and enqueues
      -- any parked awaiter on that owner's own queue. A refused registration means the close already took its
      -- registrations, so this call settles stop inline instead of submitting a read nothing could settle.
      let closedItem : Task.Item :=
        Task.Item.ofIndexed none (fun i => do
          let _ ← Task.Join.resolveFirst? cell (ctx.routeAt i) (.ok none)
          pure ())
      let some stopId ← env.onStopItem closedItem | k (.ok none) ctx
      -- The read completion may arrive on whichever thread the connection's delivery route runs it on. A
      -- settlement commits its result item through the lane-rechecked owner-origin commit on the close
      -- registration: the commit retires the registration and queues the item on the owner's lane (lane-only
      -- and no-wake on the registered owner lane, foreign fallback with wake elsewhere), while a refusal means
      -- the stop section already placed the closed item. Nothing is published here, so the cell is written only
      -- by the item that won the arbitration.
      let settle (outcome : Except IO.Error (Option (Option ByteArray))) : IO Unit := do
        let item : Task.Item :=
          Task.Item.ofIndexed none (fun i => do
            let _ ← Task.Join.resolveFirst? cell (ctx.routeAt i) outcome
            pure ())
        let _ ← env.commitStopOwner stopId item
        pure ()
      let _ ← Io.recvRaw (PinnedConn.raw pc) size (fun r => settle (match r with
        | .ok data => .ok (some data)
        | .error e => .error e))
      (Task.Async.await (show Task.Task (Except IO.Error (Option (Option ByteArray))) from
        ⟨cell, ctx.cancel⟩)).step
        (fun r ctx' => do
          match r with
          | .ok (some none) => markReadinessHalfClosed pc
          | .error e => noteReadinessIoFailure pc (toString e)
          | _ => pure ()
          k r ctx') ctx⟩

/-- The result type of a controlled pinned receive. -/
private abbrev RecvOutcome := Except LeanIn.Net.Error (Option (Option ByteArray))

/-- The claim variant of one `FastRecvState`: the owner lane claims through a boolean ref, while the
cross-thread path claims through one packed `doneBit`-tagged word that also publishes completion. -/
private inductive FastRecvClaim where
  /-- Owner-lane claim; no atomic is allocated. -/
  | lane (claimed : IO.Ref Bool)
  /-- Cross-thread claim and done word: bit 0 / the low counter records a claim, `doneBit` records finish. -/
  | shared (claimDone : AtomicUInt64)

/-- The high bit of the packed cross-thread claim/done word, stored with release semantics by the winner. -/
private def FastRecvClaim.doneBit : UInt64 := (1 : UInt64) <<< 63

/-- The lightweight one-shot state of a no-controls controlled receive: one close registration, one
claim on cleanup and settlement, and no mutex, condition variable, timer or stop observer. The owner-lane path
allocates two `IO.Ref` cells (the lane claim and cleanup); the cross-thread path allocates two cells (one packed
claim/done word and cleanup) rather than four separate claim, action, done and cleanup cells. The cross-thread
path makes no strict lock-free sequential receive claim: it keeps its Leaf context-cancellation observer and the
basemutex locks that observer takes. -/
private structure FastRecvState where
  /-- The first-wins claim: an `IO.Ref` on the owner lane, or a packed atomic word on the cross-thread path. -/
  claimState : FastRecvClaim
  /-- The cleanup: the read withdrawal action and any context-cancellation observer. -/
  cleanup : IO.Ref (Option (IO Unit) × Option (Task.Cancel × Nat))

private def FastRecvState.new (crossThread : Bool) : IO FastRecvState := do
  let claimState ←
    if crossThread then
      pure (FastRecvClaim.shared (← AtomicUInt64.new 0))
    else
      pure (FastRecvClaim.lane (← IO.mkRef false))
  let cleanup ← IO.mkRef ((none, none) : Option (IO Unit) × Option (Task.Cancel × Nat))
  pure { claimState := claimState, cleanup := cleanup }

private def FastRecvState.claim (s : FastRecvState) : IO Bool := do
  match s.claimState with
  | .shared cell => return (← AtomicUInt64.fetchAddRelaxed cell 1) == 0
  | .lane claimed =>
      if ← claimed.get then
        return false
      else
        claimed.set true
        return true

private def FastRecvState.finish (s : FastRecvState) : IO Unit := do
  match s.claimState with
  | .shared cell => AtomicUInt64.storeRelease cell FastRecvClaim.doneBit
  | .lane _ => pure ()

private def FastRecvState.waitDone (s : FastRecvState) : IO Unit := do
  match s.claimState with
  | .shared cell =>
      while ((← AtomicUInt64.loadAcquire cell) &&& FastRecvClaim.doneBit) == 0 do
        IO.sleep 0
  | .lane _ => pure ()

private def FastRecvState.cleanupLane (s : FastRecvState) : IO Unit := do
  let (withdraw?, cancelWatch?) ← s.cleanup.get
  match withdraw? with
  | some withdraw => withdraw
  | none => pure ()
  match cancelWatch? with
  | some (tok, id) => Leaf.unwatchCancel tok id
  | none => pure ()

private def FastRecvState.setWithdraw (s : FastRecvState) (withdraw : IO Unit) : IO Unit := do
  s.cleanup.set (some withdraw, none)

private def FastRecvState.setCancelWatch (s : FastRecvState) (tok : Task.Cancel) (id : Nat) : IO Unit := do
  let (withdraw?, _) ← s.cleanup.get
  s.cleanup.set (withdraw?, some (tok, id))

/-- The no-controls owner-lane receive: one owner-close registration and one first-wins read/close (and,
when observing the calling context, context-cancellation) action, with the winning action withdrawing the Lean
read registration and the context-cancellation observer when recorded, committing the single settlement on the
owner lane, and leaving every later event inert. The registration and settlement commit use the connection's
close-slot fast path when its native wait table accepts them and fall back to the inject registration otherwise.
On the cross-thread path the winner claims through the low counter of one packed word and finishes by releasing
its high `doneBit`, which a losing claimer waits on with acquire loads; the owner-lane read path keeps its
boolean lane claim. -/
private def fastControlledRecv (pc : PinnedConn) (controls : PinnedRecvControls)
    (watchContextCancel : Bool) (ctx : Task.Ctx)
    (deliver : RecvOutcome → Task.Ctx → IO Unit) : IO Unit := do
  let env := PinnedConn.envOf pc
  let state ← FastRecvState.new watchContextCancel
  let closedItem : Task.Item :=
    Task.Item.ofIndexed none (fun i => do
      if ← state.claim then
        try
          state.cleanupLane
          deliver (.error .closed) (ctx.rebind i)
          state.finish
        catch e =>
          state.finish
          throw e
      else
        state.waitDone
        deliver (.error .closed) (ctx.rebind i))
  match ← env.registerCloseSlot closedItem with
  | none =>
      deliver (.error .closed) ctx
  | some stopId =>
      let finishAction (cleanup : IO Unit) (act : IO Unit) : IO Unit := do
        if ← state.claim then
          try
            cleanup
            act
            state.finish
          catch e =>
            state.finish
            throw e
        else
          pure ()
      let settleOutcome (cleanup : IO Unit) (outcome : RecvOutcome) : IO Unit :=
        finishAction cleanup do
          let item : Task.Item :=
            Task.Item.ofIndexed none (fun i => deliver outcome (ctx.rebind i))
          let _ ← env.commitCloseSlotOwner stopId item
          pure ()
      let cancelReady ←
        if watchContextCancel then ctx.cancel.isSet else pure false
      if cancelReady then
        settleOutcome (pure () : IO Unit) (.error .cancelled)
      else
        let resumeRead (r : Except IO.Error (Option ByteArray)) : IO Unit :=
          settleOutcome state.cleanupLane (match r with
            | .ok none => .ok (some none)
            | .ok (some bytes) => .ok (some (some bytes))
            | .error e => .error (.io (toString e)))
        let armFailure : Option IO.Error ←
          try
            let withdraw ←
              Io.recvWithdrawable (PinnedConn.raw pc) controls.size (fun r => resumeRead r)
            state.setWithdraw withdraw
            if watchContextCancel then
              let cancelAct : IO Unit := do
                if ← state.claim then
                  try
                    withdraw
                    let item : Task.Item :=
                      Task.Item.ofIndexed none (fun i => deliver (.error .cancelled) (ctx.rebind i))
                    let _ ← env.commitCloseSlotOwner stopId item
                    state.finish
                  catch e =>
                    state.finish
                    throw e
                else
                  state.waitDone
              match ← Leaf.watchCancel ctx.cancel cancelAct with
              | some id => state.setCancelWatch ctx.cancel id
              | none => pure ()
            else pure ()
            pure none
          catch e =>
            pure (some e)
        match armFailure with
        | some e => settleOutcome state.cleanupLane (.error (.io (toString e)))
        | none => pure ()

/-- The mutex-guarded arbitration state of one controlled pinned receive. -/
private structure RecvArbState where
  /-- The OS thread that is arming the receive. -/
  armingTid : Nat := 0
  /-- Whether the arming thread is still recording the cleanup actions and stop observers. -/
  arming : Bool := true
  /-- Whether all cleanup actions and stop observers have been recorded. -/
  armed : Bool := false
  /-- The first non-close winner, if one has been recorded. -/
  pending : Option RecvOutcome := none
  /-- Whether a thread has claimed the right to clean up and commit the pending winner. -/
  settling : Bool := false
  /-- Whether the pending winner's cleanup and commit attempt have finished. -/
  settled : Bool := false
  /-- Whether the operation's single continuation has been published. -/
  published : Bool := false
  /-- Whether cleanup has been claimed and its recorded actions taken. -/
  cleanupStarted : Bool := false
  /-- Whether the recorded cleanup actions have finished. -/
  cleanupDone : Bool := false
  /-- The read seam's withdrawal action, once the seam returned it. -/
  withdrawRead : Option (IO Unit) := none
  /-- The caller stop token and its registered watch identity, once registered. -/
  stopWatch : Option (Task.Cancel × Nat) := none
  /-- The private arm token that owns the stop-cell waiter's cancellation registration. -/
  armCancel : Option Task.Cancel := none
  /-- The operation-context cancellation token and its registered watch identity, once registered. -/
  cancelWatch : Option (Task.Cancel × Nat) := none

/-- The cleanup actions taken once from an armed receive's state. -/
private structure RecvCleanupRefs where
  /-- The read seam's withdrawal action. -/
  withdrawRead : Option (IO Unit) := none
  /-- The caller stop token and its registered watch identity. -/
  stopWatch : Option (Task.Cancel × Nat) := none
  /-- The private arm token for the stop-cell waiter. -/
  armCancel : Option Task.Cancel := none
  /-- The operation-context cancellation token and its registered watch identity. -/
  cancelWatch : Option (Task.Cancel × Nat) := none

/-- The general controlled owner-lane receive with per-call stop and deadline arbitration. It observes the
calling step's context cancellation token when `watchContextCancel` is set, and otherwise keeps the
`recvWith?` contract's caller-stop-only behavior; the read, deadline, caller-stop, context-cancel and owner
close paths share one mutex-guarded first-wins settlement and one cleanup. -/
private def generalControlledRecv (pc : PinnedConn) (clock : Clock)
    (controls : PinnedRecvControls) (watchContextCancel : Bool)
    (ctx : Task.Ctx) (deliver : RecvOutcome → Task.Ctx → IO Unit) : IO Unit := do
  let env := PinnedConn.envOf pc
  let armingTid := (← IO.getTID).toNat
  let state ← Std.Mutex.new ({ armingTid := armingTid } : RecvArbState)
  let cv ← Std.Condvar.new
  let cleanupAll : IO Unit := do
    -- Never take cleanup refs while the arming thread is still recording them.
    state.atomicallyOnce cv
      (pred := do return (← get).armed)
      (k := pure ())
    let claimed : Option RecvCleanupRefs ← state.atomically do
      let s ← get
      if s.cleanupStarted || s.cleanupDone then
        return none
      else
        set { s with cleanupStarted := true,
                     withdrawRead := none, stopWatch := none, armCancel := none,
                     cancelWatch := none }
        return some { withdrawRead := s.withdrawRead
                      stopWatch := s.stopWatch
                      armCancel := s.armCancel
                      cancelWatch := s.cancelWatch }
    match claimed with
    | none =>
        state.atomicallyOnce cv
          (pred := do return (← get).cleanupDone)
          (k := pure ())
    | some refs =>
        try
          let mut acts : List (IO Unit) := []
          match refs.withdrawRead with
          | some withdraw => acts := acts ++ [withdraw]
          | none => pure ()
          match refs.stopWatch with
          | some (tok, id) => acts := acts ++ [Task.Cancel.unwatch tok id]
          | none => pure ()
          match refs.armCancel with
          | some ac => acts := acts ++ [Task.Cancel.cancel ac]
          | none => pure ()
          match refs.cancelWatch with
          | some (tok, id) => acts := acts ++ [Leaf.unwatchCancel tok id]
          | none => pure ()
          let failure ← IO.mkRef (none : Option IO.Error)
          for act in acts do
            try act
            catch e =>
              match ← failure.get with
              | none => failure.set (some e)
              | some _ => pure ()
          match ← failure.get with
          | some e => throw e
          | none => pure ()
        finally
          state.atomically do
            set { (← get) with cleanupDone := true }
            cv.notifyAll
  let publish (outcome : RecvOutcome) (ctx' : Task.Ctx) : IO Unit := do
    let first ← state.atomically do
      let s ← get
      if s.published then return false
      set { s with published := true }
      return true
    if first then deliver outcome ctx' else pure ()
  let closedItem : Task.Item :=
    Task.Item.ofIndexed none (fun i => do
      cleanupAll
      publish (.error .closed) (ctx.rebind i))
  match ← env.onStopItem closedItem with
  | none =>
      deliver (.error .closed) ctx
  | some stopId =>
      let settlePending : IO Unit := do
        let claimed? : Option RecvOutcome ← state.atomically do
          let s ← get
          match s.pending with
          | some outcome =>
              if s.armed && !s.settling && !s.settled then
                set { s with settling := true }
                return some outcome
              else
                return none
          | none => return none
        match claimed? with
        | none => pure ()
        | some outcome =>
            try
              cleanupAll
              let item : Task.Item :=
                Task.Item.ofIndexed none (fun i => publish outcome (ctx.rebind i))
              let _ ← env.commitStopOwner stopId item
              pure ()
            finally
              state.atomically do
                set { (← get) with settled := true }
                cv.notifyAll
      let waitSettled : IO Unit := do
        let done? ← state.atomically do return (← get).settled
        if !done? then
          state.atomicallyOnce cv
            (pred := do return (← get).settled)
            (k := pure ())
      let recordWinner (outcome : RecvOutcome) : IO Unit := do
        let tid := (← IO.getTID).toNat
        let first ← state.atomically do
          let s ← get
          if s.pending.isSome then return false
          set { s with pending := some outcome }
          return true
        if !first then return ()
        let s ← state.atomically do return (← get)
        if !s.armed && tid != s.armingTid then
          state.atomicallyOnce cv
            (pred := do return (← get).armed)
            (k := pure ())
        if s.armed || tid != s.armingTid then
          settlePending
          waitSettled
      let recordStopWinner : IO Unit := do
        let tid := (← IO.getTID).toNat
        let first ← state.atomically do
          let s ← get
          if s.pending.isSome then return false
          set { s with pending := some (.error .cancelled) }
          return true
        let s ← state.atomically do return (← get)
        if !s.armed && tid == s.armingTid then
          -- A stop or context cancellation observed synchronously while the arming thread is still
          -- recording its actions: that thread settles the recorded winner before the step returns.
          pure ()
        else
          if !s.armed then
            state.atomicallyOnce cv
              (pred := do return (← get).armed)
              (k := pure ())
          if first then settlePending
          -- A stop or context-cancellation observer invoked off the arming thread returns only after
          -- the winner's cleanup and commit attempt have completed, including when another observer
          -- already claimed pending.
          waitSettled
      let stopReady ← match controls.stop with
        | none => pure false
        | some stop =>
            if ← stop.token.isSet then pure true
            else pure ((← stop.cell.value?).isSome)
      let cancelReady ←
        if watchContextCancel then ctx.cancel.isSet else pure false
      if stopReady || cancelReady then
        -- A ready stop surface or context cancellation was already fired before the call: submit no
        -- read and install no observers, and settle .cancelled through the registered close settlement.
        state.atomically do
          let s ← get
          let s :=
            if s.pending.isNone then
              { s with pending := some (.error .cancelled) }
            else s
          set { s with arming := false, armed := true }
          cv.notifyAll
        settlePending
        waitSettled
      else
        let armCancel? ← match controls.stop with
          | some _ =>
              let ac ← Task.Cancel.new
              state.atomically do
                set { (← get) with armCancel := some ac }
              pure (some ac)
          | none => pure (none : Option Task.Cancel)
        let resumeRead : Option (Except IO.Error (Option ByteArray)) → IO Unit :=
          fun r => recordWinner (match r with
            | none => .ok none
            | some (.ok none) => .ok (some none)
            | some (.ok (some bytes)) => .ok (some (some bytes))
            | some (.error e) => .error (.io (toString e)))
        let armFailure : Option IO.Error ←
          try
            let withdraw ←
              match controls.deadline with
              | none =>
                  Io.recvWithdrawable (PinnedConn.raw pc) controls.size
                    (fun r => resumeRead (some r))
              | some d =>
                  if clock.swept then
                    Io.recvStallWithdrawable (PinnedConn.raw pc) d controls.size resumeRead
                  else
                    Io.recvTimeoutWithdrawable (PinnedConn.raw pc)
                      clock.scheduleCancel d controls.size resumeRead
            state.atomically do
              set { (← get) with withdrawRead := some withdraw }
            match controls.stop, armCancel? with
            | some stop, some ac =>
                let watch? ← Task.Cancel.watch stop.token recordStopWinner
                match watch? with
                | some id =>
                    state.atomically do
                      set { (← get) with stopWatch := some (stop.token, id) }
                | none => pure ()
                let armCtx := { ctx with cancel := ac }
                Task.Join.onReady stop.cell armCtx (fun _ _ => recordStopWinner)
            | _, _ => pure ()
            if watchContextCancel then
              match ← Leaf.watchCancel ctx.cancel recordStopWinner with
              | some id =>
                  state.atomically do
                    set { (← get) with cancelWatch := some (ctx.cancel, id) }
              | none => pure ()
            else pure ()
            pure none
          catch e =>
            pure (some e)
        state.atomically do
          let s ← get
          let s :=
            match armFailure with
            | some e =>
                if s.pending.isNone then
                  { s with pending := some (.error (.io (toString e))) }
                else s
            | none => s
          set { s with arming := false, armed := true }
          cv.notifyAll
        settlePending
        let pendingNow ← state.atomically do return (← get).pending.isSome
        if pendingNow then waitSettled

/-- The owner-lane check and dispatch shared by `recvWith?` (which keeps its caller-stop-only contract) and
`recvWithPinned` (which also observes the calling context's cancellation token). -/
private def controlledRecv (pc : PinnedConn) (clock : Clock) (controls : PinnedRecvControls)
    (what : String) (watchContextCancel : Bool) (ctx : Task.Ctx)
    (deliver : RecvOutcome → Task.Ctx → IO Unit) : IO Unit := do
  let env := PinnedConn.envOf pc
  let deliverWrapped (outcome : RecvOutcome) (ctx' : Task.Ctx) : IO Unit := do
    match outcome with
    | .ok (some none) => markReadinessHalfClosed pc
    | .error (.io msg) => noteReadinessIoFailure pc msg
    | _ => pure ()
    deliver outcome ctx'
  match ctx.currentOwnerLane? with
  | none =>
      deliverWrapped (.error (.io (toString (laneRefusal what none env.owner)))) ctx
  | some lane =>
      if !laneOwns (some lane) env.executorToken env.owner then
        deliverWrapped (.error (.io (toString (laneRefusal what (some lane) env.owner)))) ctx
      else if controls.deadline.isNone && controls.stop.isNone then
        let ctx? := if watchContextCancel then some ctx else none
        if ← eagerRecvGateOpen pc env ctx? then
          match ← takeLookahead pc controls.size with
          | some bytes => deliverWrapped (.ok (some (some bytes))) ctx
          | none =>
            match ← (Io.ownerBufferedRead (PinnedConn.raw pc) controls.size).run with
            | .data bytes => deliverWrapped (.ok (some (some bytes))) ctx
            | .eof => deliverWrapped (.ok (some none)) ctx
            | .declined => fastControlledRecv pc controls watchContextCancel ctx deliverWrapped
        else
          fastControlledRecv pc controls watchContextCancel ctx deliverWrapped
      else
        let stopReady ← match controls.stop with
          | none => pure false
          | some stop =>
              if ← stop.token.isSet then pure true
              else pure ((← stop.cell.value?).isSome)
        let cancelReady ←
          if watchContextCancel then ctx.cancel.isSet else pure false
        let ctx? := if watchContextCancel then some ctx else none
        if stopReady || cancelReady then
          generalControlledRecv pc clock controls watchContextCancel ctx deliverWrapped
        else if ← eagerRecvGateOpen pc env ctx? then
          match ← takeLookahead pc controls.size with
          | some bytes => deliverWrapped (.ok (some (some bytes))) ctx
          | none => generalControlledRecv pc clock controls watchContextCancel ctx deliverWrapped
        else
          generalControlledRecv pc clock controls watchContextCancel ctx deliverWrapped

/-- **A machine-awaitable, cancelable receive over a pinned connection.** One read is submitted through a
withdrawable read seam chosen by `controls.deadline` and `clock.swept`: no deadline uses `Io.recvWithdrawable`, a
swept clock uses `Io.recvStallWithdrawable`, and a scheduled clock uses `Io.recvTimeoutWithdrawable` with
`clock.scheduleCancel`. The result is the Option-shaped contract directly: `.ok (some (some bytes))` is data
(including a short read, with no hidden retry or accumulation), `.ok (some none)` is clean end of stream,
`.ok none` is per-call deadline or stall expiry, `.error .cancelled` is the caller stop arm firing, `.error
.closed` is the connection owner's close arbitrated by this operation, `.error (.io ...)` is a raw read or loop
failure with its carrier description, and a foreign-lane refusal is `.error (.io ...)` before any socket
submission.

The caller stop arm, when supplied, observes both `stop.token` through `Task.Cancel.watch` and `stop.cell`
through `Join.onReady` under a private arm token; any winner withdraws the accepted read, retires its timer or
stall slot, detaches both stop observers (leaving `Join.waiterCount stop.cell = 0`), and commits the single
settlement on the connection owner lane. The owner-close registration is the arbitration with a concurrent
owner close: a locally claimed read, deadline or stop winner always cleans up and attempts `commitStopOwner`
(lane-rechecked, falling back to the foreign commit off-owner), and a refused commit means the stop section
already queued the closed settlement, which runs the same idempotent
cleanup and publishes `.error .closed` on the owner lane.

When `controls.deadline = none` and `controls.stop = none` and the owner route is live with the explicit close
flag unset (and, for `PinnedConn.recvWithPinned`, `ctx.cancel` unset too), the owner-lane path first attempts one
synchronous take of already-buffered bytes or repeatable end of stream: `.ok (some (some bytes))` data and
`.ok (some none)` end of stream settle inline with no close registration, stop hook, cancel observer, read
submission, join cell or pinned-lane item. A declined take or a closed, stopped or cancelled gate runs the
lightweight owner-lane fast path: one owner-close registration and one one-shot read/close winner with no fresh
mutex, condition variable, timer or stop observer, preserving the outcomes, cleanup and late-completion
inertness above (with default controls, a ready stop or already-set observed `ctx.cancel` settles cancelled on
that path). The calling task's operation-context cancellation token (`ctx.cancel`) is not observed by
`recvWith?`; `PinnedConn.recvWithPinned` observes it. Compiled pinned bodies awaiting this operation on the
carried connection may use the internal lowering helper's same buffered inline gate and typed fallback. A clean
end of stream records the readiness half-close flag and a reset-class `.io` failure records the readiness reset
flag, separate from the `PinnedConn.readEvent` flags.

**Limit:** withdrawing this operation's Lean registration makes its completion inert and retires its timer or
stall slot, but a native libuv read request already accepted by a loop cannot be recalled; a later native
completion is consumed into a discarded outcome. This is not a lossless-cancelable receive.

**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvWith? (pc : PinnedConn) (clock : Clock)
    (controls : PinnedRecvControls := {}) :
    Task.EAsync LeanIn.Net.Error (Option (Option ByteArray)) :=
  ⟨fun k ctx =>
    controlledRecv pc clock controls "PinnedConn.recvWith?" false ctx
      (fun outcome ctx' => k outcome ctx')⟩

/-- **Receive with per-call controls directly in a pinned step.** Runs inline in the current `Pinned` step on
the connection's owner lane — no `placeOn`, no compiled machine and no `awaitOp` — and returns the typed
outcome as a value: `.ok (some (some bytes))` is data including a short read (one read per call, no hidden retry
or accumulation); `.ok (some none)` is clean end of stream; `.ok none` is per-call deadline or stall expiry on
the swept and scheduled branches alike; `.error .cancelled` is a ready or fired caller stop arm or the calling
step's `ctx.cancel` token; `.error .closed` is the connection owner's close when it wins the close registration
(a refused registration settles inline, and a refused commit leaves the close section's closed settlement);
`.error (.io ...)` is a raw read or loop failure or an absent/foreign owner-lane refusal before any socket
submission.

The owner-lane and registration checks precede any socket work: an absent or foreign calling-lane identity
refuses `.error (.io ...)` first, then a close registration the owner's stop section already took settles
`.error .closed`, then a ready caller stop or already-set `ctx.cancel` settles `.error .cancelled` without
submitting a read. A fired read, deadline/stall, caller stop, `ctx.cancel` or owner close is arbitrated
first-wins, and the single winner withdraws the Lean read registration exactly once where applicable, retires
any timer/stall slot, detaches the stop and context-cancellation observers (leaving `Join.waiterCount
stop.cell = 0` where a stop cell was supplied), and settles once on the connection owner lane; late
completions and late stop/cancel signals are inert.

With the default controls (`deadline = none`, `stop = none`) and a live owner route with the explicit close flag
unset and `ctx.cancel` unset, the owner-lane path first attempts one synchronous take of already-buffered bytes
or repeatable end of stream: `.ok (some (some bytes))` data and `.ok (some none)` end of stream settle inline
with no close registration, stop hook, cancel observer, read submission, join cell or pinned-lane item. A
declined take or a closed, stopped or cancelled gate runs the lightweight owner-lane fast path: one close
registration and one one-shot read/close/context-cancel winner with cleanup, no fresh mutex, condition variable,
timer or stop observer, and no timer arming. The calling context's cancellation observer is the only
cross-thread participant on that path and is detached when another winner settles or has already been drained by
the cancellation it observed.

**Limit:** withdrawing this operation's Lean registration makes its completion inert and retires any timer or
stall slot, but a native libuv read request already accepted by a loop cannot be recalled; a later native
completion is consumed into a discarded outcome. There is no general weak-memory proof, and this operation
makes no lossless-cancelable receive promise. A clean end of stream records the readiness half-close flag and a
reset-class `.io` failure records the readiness reset flag, separate from the `PinnedConn.readEvent` flags.

**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recvWithPinned (pc : PinnedConn) (clock : Clock)
    (controls : PinnedRecvControls := {}) :
    Pinned (Except LeanIn.Net.Error (Option (Option ByteArray))) :=
  Pinned.ofRun fun env => ⟨fun k ctx =>
    let ctxLocal : Task.Ctx := { ctx with «local» := env.«local» }
    controlledRecv pc clock controls "PinnedConn.recvWithPinned" true ctxLocal
      (fun outcome ctx' => k (.ok outcome) ctx')⟩

/-- The result type of one plain machine-awaitable pinned receive. -/
private abbrev RecvAsyncOutcome := Except LeanIn.Net.Error (Option ByteArray)

/-- The cleanup actions taken once from an armed `PinnedConn.recvAsync`. -/
private structure RecvAsyncCleanupRefs where
  /-- The read seam's withdrawal action. -/
  withdrawRead : Option (IO Unit) := none
  /-- The operation-context cancellation token and its observer identity. -/
  cancelWatch : Option (Task.Cancel × Nat) := none

/-- The mutex-guarded arbitration state of one plain machine-awaitable pinned receive. -/
private structure RecvAsyncArbState where
  /-- The OS thread that is arming the receive. -/
  armingTid : Nat := 0
  /-- Whether the arming thread is still recording the cleanup actions and cancellation observer. -/
  arming : Bool := true
  /-- Whether all cleanup actions and the cancellation observer have been recorded. -/
  armed : Bool := false
  /-- The first non-close winner, if one has been recorded. -/
  pending : Option RecvAsyncOutcome := none
  /-- Whether a thread has claimed the right to clean up and commit the pending winner. -/
  settling : Bool := false
  /-- Whether the pending winner's cleanup and commit attempt have finished. -/
  settled : Bool := false
  /-- Whether the operation's single continuation has been published. -/
  published : Bool := false
  /-- Whether cleanup has been claimed and its recorded actions taken. -/
  cleanupStarted : Bool := false
  /-- Whether the recorded cleanup actions have finished. -/
  cleanupDone : Bool := false
  /-- The read seam's withdrawal action, once the seam returned it. -/
  withdrawRead : Option (IO Unit) := none
  /-- The operation-context cancellation token and its observer identity, once registered. -/
  cancelWatch : Option (Task.Cancel × Nat) := none

/-- **A plain machine-awaitable receive over a pinned connection.** One read is submitted through
`Io.recvWithdrawable` and the result is the Option-shaped contract directly: `.ok (some bytes)` is data
(including a short read, with no hidden retry or accumulation), `.ok none` is clean end of stream,
`.error (.io ...)` is a raw read or loop failure, registration-ticket exhaustion, or a foreign/absent-lane
refusal (reported before any socket submission), `.error .closed` is the connection owner's close, and
`.error .cancelled` is the cancellation of the operation context's token. There is no Clock, no deadline, no
timer and no per-call control.

When the owner route is live, the explicit close flag is unset and the calling context's cancellation token is
unset, the owner-lane path first attempts one synchronous take of already-buffered bytes or repeatable end of
stream: `.ok (some bytes)` data and `.ok none` end of stream settle inline before any mutex, condition variable,
stop registration, read submission or pinned-lane item. A declined take, a closed or cancelled gate, a stop or
read error runs the existing mutex/condvar path below unchanged. Compiled pinned bodies awaiting this operation
on the carried connection may use the internal lowering helper's same buffered inline gate and typed fallback.

The closed settlement item is registered before the read is submitted, so no close can fire without taking
the registration; a refused registration settles `.error .closed` inline without submitting a read. Read
completion, owner close and context cancellation are arbitrated first-wins under one private mutex/condvar
state. The single winner withdraws the Lean read registration exactly once, detaches the cancellation observer
registered through `Leaf.watchCancel`, retires the stop registration on an accepted lane-rechecked
`env.commitStopOwner`, and publishes once on the connection owner lane. A refused commit means the owner stop
section already owns settlement, so the registered closed item cleans up and publishes `.error .closed` on the
owner lane; late read completions, late close candidates and late cancellation are inert. A clean end of stream
records the readiness half-close flag and a reset-class `.io` failure records the readiness reset flag, both
separate from the `PinnedConn.readEvent` flags.

**Limit:** withdrawing this operation's Lean registration makes its completion inert, but a native libuv read
request already accepted by a loop cannot be recalled; a later native completion is consumed into a discarded
outcome.

**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def recvAsync (pc : PinnedConn) (size : UInt64 := 65536) :
    Task.EAsync LeanIn.Net.Error (Option ByteArray) :=
  ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ctx.currentOwnerLane? with
    | none =>
        k (.error (.io (toString (laneRefusal "PinnedConn.recvAsync" none env.owner)))) ctx
    | some lane =>
        if !laneOwns (some lane) env.executorToken env.owner then
          k (.error (.io (toString (laneRefusal "PinnedConn.recvAsync" (some lane) env.owner)))) ctx
        else
          if ← eagerRecvGateOpen pc env (some ctx) then
            match ← takeLookahead pc size with
            | some bytes => return (← k (.ok (some bytes)) ctx)
            | none =>
              match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
              | .data bytes => return (← k (.ok (some bytes)) ctx)
              | .eof => do
                  markReadinessHalfClosed pc
                  return (← k (.ok none) ctx)
              | .declined => pure ()
          else pure ()
          let armingTid := (← IO.getTID).toNat
          let state ← Std.Mutex.new ({ armingTid := armingTid } : RecvAsyncArbState)
          let cv ← Std.Condvar.new
          let cleanupAll : IO Unit := do
            -- Never take cleanup refs while the arming thread is still recording them.
            state.atomicallyOnce cv
              (pred := do return (← get).armed)
              (k := pure ())
            let claimed : Option RecvAsyncCleanupRefs ← state.atomically do
              let s ← get
              if s.cleanupStarted || s.cleanupDone then
                return none
              else
                set { s with cleanupStarted := true,
                             withdrawRead := none, cancelWatch := none }
                return some { withdrawRead := s.withdrawRead
                              cancelWatch := s.cancelWatch }
            match claimed with
            | none =>
                state.atomicallyOnce cv
                  (pred := do return (← get).cleanupDone)
                  (k := pure ())
            | some refs =>
                try
                  let mut acts : List (IO Unit) := []
                  match refs.withdrawRead with
                  | some withdraw => acts := acts ++ [withdraw]
                  | none => pure ()
                  match refs.cancelWatch with
                  | some (tok, id) => acts := acts ++ [Leaf.unwatchCancel tok id]
                  | none => pure ()
                  let failure ← IO.mkRef (none : Option IO.Error)
                  for act in acts do
                    try act
                    catch e =>
                      match ← failure.get with
                      | none => failure.set (some e)
                      | some _ => pure ()
                  match ← failure.get with
                  | some e => throw e
                  | none => pure ()
                finally
                  state.atomically do
                    set { (← get) with cleanupDone := true }
                    cv.notifyAll
          let publish (outcome : RecvAsyncOutcome) (ctx' : Task.Ctx) : IO Unit := do
            let first ← state.atomically do
              let s ← get
              if s.published then return false
              set { s with published := true }
              return true
            if first then
              match outcome with
              | .ok none => markReadinessHalfClosed pc
              | .error (.io msg) => noteReadinessIoFailure pc msg
              | _ => pure ()
              k outcome ctx'
            else pure ()
          let closedItem : Task.Item :=
            Task.Item.ofIndexed none (fun i => do
              cleanupAll
              publish (.error .closed) (ctx.rebind i))
          match ← env.onStopItem closedItem with
          | none =>
              k (.error .closed) ctx
          | some stopId =>
              let settlePending : IO Unit := do
                let claimed? : Option RecvAsyncOutcome ← state.atomically do
                  let s ← get
                  match s.pending with
                  | some outcome =>
                      if s.armed && !s.settling && !s.settled then
                        set { s with settling := true }
                        return some outcome
                      else
                        return none
                  | none => return none
                match claimed? with
                | none => pure ()
                | some outcome =>
                    try
                      cleanupAll
                      let item : Task.Item :=
                        Task.Item.ofIndexed none (fun i => publish outcome (ctx.rebind i))
                      let _ ← env.commitStopOwner stopId item
                      pure ()
                    finally
                      state.atomically do
                        set { (← get) with settled := true }
                        cv.notifyAll
              let waitSettled : IO Unit := do
                let done? ← state.atomically do return (← get).settled
                if !done? then
                  state.atomicallyOnce cv
                    (pred := do return (← get).settled)
                    (k := pure ())
              let recordReadWinner (outcome : RecvAsyncOutcome) : IO Unit := do
                let tid := (← IO.getTID).toNat
                let first ← state.atomically do
                  let s ← get
                  if s.pending.isSome then return false
                  set { s with pending := some outcome }
                  return true
                if !first then return ()
                let s ← state.atomically do return (← get)
                if !s.armed && tid != s.armingTid then
                  state.atomicallyOnce cv
                    (pred := do return (← get).armed)
                    (k := pure ())
                if s.armed || tid != s.armingTid then
                  settlePending
                  waitSettled
              let recordCancelWinner : IO Unit := do
                let tid := (← IO.getTID).toNat
                let first ← state.atomically do
                  let s ← get
                  if s.pending.isSome then return false
                  set { s with pending := some (.error .cancelled) }
                  return true
                let s ← state.atomically do return (← get)
                if !s.armed && tid == s.armingTid then
                  -- A cancellation observed synchronously while the arming thread is still recording its
                  -- actions: that thread settles the recorded winner before the recvAsync step returns.
                  pure ()
                else
                  if !s.armed then
                    state.atomicallyOnce cv
                      (pred := do return (← get).armed)
                      (k := pure ())
                  if first then settlePending
                  -- A cancellation observer invoked off the arming thread returns only after the winner's
                  -- cleanup and commit attempt have completed, including when the read already claimed pending.
                  waitSettled
              let armFailure : Option IO.Error ←
                try
                  let withdraw ←
                    Io.recvWithdrawable (PinnedConn.raw pc) size (fun r =>
                      recordReadWinner (match r with
                        | .ok data => .ok data
                        | .error e => .error (.io (toString e))))
                  state.atomically do
                    set { (← get) with withdrawRead := some withdraw }
                  match ← Leaf.watchCancel ctx.cancel recordCancelWinner with
                  | some id =>
                      state.atomically do
                        set { (← get) with cancelWatch := some (ctx.cancel, id) }
                  | none => pure ()
                  pure none
                catch e =>
                  pure (some e)
              state.atomically do
                let s ← get
                let s :=
                  match armFailure with
                  | some e =>
                      if s.pending.isNone then
                        { s with pending := some (.error (.io (toString e))) }
                      else s
                  | none => s
                set { s with arming := false, armed := true }
                cv.notifyAll
              settlePending
              let pendingNow ← state.atomically do return (← get).pending.isSome
              if pendingNow then waitSettled⟩

/-- **One typed readiness event over a pinned connection.** The owner-lane guard runs first, refusing an absent
lane or another executor/worker before any socket read or flag mutation. A previously observed sticky peer reset
answers `.ok .peerReset`, and otherwise a previously observed peer end of stream answers `.ok .peerClose`, both
without submitting a socket read. Otherwise one read is delegated to `PinnedConn.recvAsync`: `.ok (some bytes)`
answers `.ok (.readable bytes)` losslessly, `.ok none` marks the sticky peer-closed flag release and answers
`.ok .peerClose`, `.error (.io msg)` whose message names `ECONNRESET` or "connection reset" marks the sticky
peer-reset flag release and answers `.ok .peerReset`, every other `.error (.io msg)` is returned unchanged, and
`.error .closed`/`.error .cancelled` are returned unchanged. Each call performs at most one read with no hidden
retry or accumulation, and `recvAsync`'s cleanup, stop, cancellation and owner-lane settlement are preserved by
delegation.

**Limits:** the `PinnedConnState` peer-closed and peer-reset flags are set only by `PinnedConn.readEvent`; the
separate sticky readiness `peerHalfClosed`/`peerReset` flags are recorded by `PinnedConn.observeReadiness`/`PinnedConn.readinessAsync` and by clean EOF/reset-class failures surfaced by every `PinnedConn` receive surface; reset classification is by the libuv `ECONNRESET` message text; and one native read already accepted by a loop cannot
be recalled.

**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def readEvent (pc : PinnedConn) (size : UInt64 := 65536) :
    Task.EAsync LeanIn.Net.Error PinnedConnEvent :=
  ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ctx.currentOwnerLane? with
    | none =>
        k (.error (.io (toString (laneRefusal "PinnedConn.readEvent" none env.owner)))) ctx
    | some lane =>
        if !laneOwns (some lane) env.executorToken env.owner then
          k (.error (.io (toString (laneRefusal "PinnedConn.readEvent" (some lane) env.owner)))) ctx
        else
          let impl := PinnedConn.toImpl pc
          if ← atomicFlagRead impl.peerResetFlag then
            k (.ok .peerReset) ctx
          else if ← atomicFlagRead impl.peerClosedFlag then
            k (.ok .peerClose) ctx
          else
            (recvAsync pc size).step (fun r ctx' => match r with
              | .ok (some bytes) => k (.ok (.readable bytes)) ctx'
              | .ok none => do
                  markFlag impl.peerClosedFlag
                  k (.ok .peerClose) ctx'
              | .error (.io msg) =>
                  if isConnectionResetMessage msg then do
                    markFlag impl.peerResetFlag
                    k (.ok .peerReset) ctx'
                  else k (.error (.io msg)) ctx'
              | .error e => k (.error e) ctx') ctx⟩

/-- **A monotonic state snapshot of a pinned connection.** Requires the calling step's owner lane before reading
any flag, then loads the explicit-close, write-shutdown, peer-closed and peer-reset flags with acquire loads and
returns them as one snapshot. The flags never clear, so later observations are monotonic.

**Limits:** the peer flags reflect only what `PinnedConn.readEvent` has recorded, the write-shutdown flag only
what `PinnedConn.shutdown` has recorded, and the snapshot is a point-in-time read of separate flags rather than
an atomic bundle across concurrent writers.

**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def state (pc : PinnedConn) : Pinned PinnedConnState :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.state"
    let impl := PinnedConn.toImpl pc
    let closed ← monadLift (atomicClosedRead impl.closedFlag)
    let writeShutdown ← monadLift (atomicFlagRead impl.writeShutdownFlag)
    let peerClosed ← monadLift (atomicFlagRead impl.peerClosedFlag)
    let peerReset ← monadLift (atomicFlagRead impl.peerResetFlag)
    pure { closed := closed, writeShutdown := writeShutdown, peerClosed := peerClosed,
           peerReset := peerReset }

/-- **An immediate non-consuming readiness snapshot of a pinned connection.** Requires the calling step's owner
lane first, refusing an absent or foreign lane with a pinned `userError` naming `PinnedConn.observeReadiness`
before any flag read, lookahead touch or socket work. When the connection's lookahead is empty, the owner route
is live, the connection-closed flag is unset and the calling context's cancellation token is unset, it attempts
one synchronous owner-lane buffered take and moves up to `size` bytes from the native read buffer into the
connection-private lookahead, or records repeatable end of stream as the readiness half-close observation; a
declined take performs no read. It reports `readable` and `pendingBytes` from the lookahead, the readiness
`peerHalfClosed` and `peerReset` flags (recorded by a readiness observation and by every `PinnedConn` receive
surface that surfaces a clean end of stream or reset-class failure), the connection-private explicit-close
`closed` flag (set only by `PinnedConn.close`, not by owner stop or route teardown), and the existing
`writeShutdown` flag. It returns inline in the calling pinned step with no park, stop registration, timer, mutex,
condition variable, blocking-pool thread or socket submission, and an idle connection returns an all-false
snapshot instead of blocking. Pending bytes are not consumed from the consumer stream: a subsequent `PinnedConn`
receive drains the lookahead first and returns the same bytes in order.

**Limits:** the readiness peer flags are sticky and separate from the `PinnedConn.readEvent` sticky peer flags;
`peerHalfClosed` is recorded when a readiness observation or any `PinnedConn` receive surface surfaces a clean
end of stream, and `peerReset` when `PinnedConn.readinessAsync` or such a receive surface surfaces a reset-class
`.io` failure; `pendingBytes` is a lower bound (the native read buffer may hold more); reset classification is by
the libuv `ECONNRESET`/connection-reset message text and an immediate observation cannot see a native reset
before a receive or wait surfaces it; and a native read request already accepted by a loop cannot be recalled.

**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def observeReadiness (pc : PinnedConn) (size : UInt64 := 65536) :
    Pinned PinnedConnReadiness :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.observeReadiness"
    ⟨fun k ctx => do
      let snap ← readinessNow pc env size (some ctx)
      k (.ok snap) ctx⟩

/-- **An awaitable, non-consuming readiness wait over a pinned connection.** The owner-lane guard runs first,
refusing an absent lane or another executor/worker as `.error (.io ...)` naming `PinnedConn.readinessAsync`
before any socket submission or flag mutation. It first performs the same immediate non-consuming observation
as `PinnedConn.observeReadiness`; when the snapshot already reports `readable`, `peerHalfClosed`, `peerReset` or
`closed`, it returns `.ok snapshot` without submitting a read. Otherwise it delegates at most one read to
`PinnedConn.recvAsync` and classifies its outcome: data bytes are stashed in the connection-private lookahead
(preserving order) and reported with `readable = true` and `pendingBytes = bytes.size`; clean end of stream marks
the readiness half-close flag release and answers `.ok` with `peerHalfClosed = true`; a reset-class `.io`
failure marks the readiness reset flag release and answers `.ok` with `peerReset = true`; an explicit local close
(the connection-private explicit-close flag set only by `PinnedConn.close`, whether already observed or a
delegation `.error (.io ...)`/`.error .closed` on an explicitly closed connection) answers `.ok` with
`closed = true`; owner-executor stop and route teardown without explicit close answer `.error .closed`;
operation-context cancellation answers `.error .cancelled`; and every other `.io` failure is returned unchanged.
Each call performs at most one delegated read with no hidden retry, accumulation, timer or blocking pool, and
`recvAsync`'s stop, cancellation, close and owner-lane settlement are preserved by delegation.

**Limits:** the readiness peer flags are sticky and separate from the `PinnedConn.readEvent` sticky peer flags;
`peerHalfClosed` is recorded when a readiness observation or any `PinnedConn` receive surface surfaces a clean
end of stream, and `peerReset` when `PinnedConn.readinessAsync` or such a receive surface surfaces a reset-class
`.io` failure; `pendingBytes` is a lower bound (the native read buffer may hold more); reset classification is by
the libuv `ECONNRESET`/connection-reset message text and an immediate observation cannot see a native reset
before a receive or wait surfaces it; and a native read request already accepted by a loop cannot be recalled.

**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def readinessAsync (pc : PinnedConn) (size : UInt64 := 65536) :
    Task.EAsync LeanIn.Net.Error PinnedConnReadiness :=
  ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ctx.currentOwnerLane? with
    | none =>
        k (.error (.io (toString (laneRefusal "PinnedConn.readinessAsync" none env.owner)))) ctx
    | some lane =>
        if !laneOwns (some lane) env.executorToken env.owner then
          k (.error (.io (toString (laneRefusal "PinnedConn.readinessAsync" (some lane) env.owner)))) ctx
        else
          let snap ← readinessNow pc env size (some ctx)
          if snap.readable || snap.peerHalfClosed || snap.peerReset || snap.closed then
            k (.ok snap) ctx
          else
            let impl := PinnedConn.toImpl pc
            (recvAsync pc size).step (fun r ctx' => match r with
              | .ok (some bytes) => do
                  stashLookahead pc bytes
                  let snap' ← readinessSnapshot pc
                  k (.ok snap') ctx'
              | .ok none => do
                  markFlag impl.readinessHalfClosedFlag
                  let snap' ← readinessSnapshot pc
                  k (.ok snap') ctx'
              | .error (.io msg) => do
                  if isConnectionResetMessage msg then
                    markFlag impl.readinessResetFlag
                    let snap' ← readinessSnapshot pc
                    k (.ok snap') ctx'
                  else if ← PinnedConn.isExplicitlyClosed pc then
                    let snap' ← readinessSnapshot pc
                    k (.ok snap') ctx'
                  else
                    k (.error (.io msg)) ctx'
              | .error .closed => do
                  if ← PinnedConn.isExplicitlyClosed pc then
                    let snap' ← readinessSnapshot pc
                    k (.ok snap') ctx'
                  else
                    k (.error .closed) ctx'
              | .error e => k (.error e) ctx') ctx⟩

/-- The result type of one plain machine-awaitable pinned write. -/
private abbrev SendAsyncOutcome := Except LeanIn.Net.Error Unit

/-- The cleanup actions taken once from an armed machine-awaitable pinned write. -/
private structure SendAsyncCleanupRefs where
  /-- The write seam's withdrawal action. -/
  withdrawWrite : Option (IO Unit) := none
  /-- The operation-context cancellation token and its observer identity. -/
  cancelWatch : Option (Task.Cancel × Nat) := none

/-- The mutex-guarded arbitration state of one plain machine-awaitable pinned write. -/
private structure SendAsyncArbState where
  /-- The OS thread that is arming the write. -/
  armingTid : Nat := 0
  /-- Whether the arming thread is still recording the cleanup actions and cancellation observer. -/
  arming : Bool := true
  /-- Whether all cleanup actions and the cancellation observer have been recorded. -/
  armed : Bool := false
  /-- The first non-close winner, if one has been recorded. -/
  pending : Option SendAsyncOutcome := none
  /-- Whether a thread has claimed the right to clean up and commit the pending winner. -/
  settling : Bool := false
  /-- Whether the pending winner's cleanup and commit attempt have finished. -/
  settled : Bool := false
  /-- Whether the operation's single continuation has been published. -/
  published : Bool := false
  /-- Whether cleanup has been claimed and its recorded actions taken. -/
  cleanupStarted : Bool := false
  /-- Whether the recorded cleanup actions have finished. -/
  cleanupDone : Bool := false
  /-- The write seam's withdrawal action, once the seam returned it. -/
  withdrawWrite : Option (IO Unit) := none
  /-- The operation-context cancellation token and its observer identity, once registered. -/
  cancelWatch : Option (Task.Cancel × Nat) := none

/-- The strictly lock-free eager-send gate: route live, operation context not cancelled, explicit close flag
not set. It reads only atomic values and never touches the connection lifecycle mutex or any registry lock. -/
private def eagerSendGateOpen (pc : PinnedConn) (env : PinnedEnv) (ctx : Task.Ctx) : IO Bool := do
  if !(← env.routeLive) then return false
  if ← Task.Cancel.isSet ctx.cancel then return false
  if ← PinnedConn.isClosed pc then return false
  return true

/-- The total byte count of a chunk array, in array order. -/
private def chunksTotalBytes (chunks : Array ByteArray) : Nat := Id.run do
  let mut total := 0
  for c in chunks do
    total := total + c.size
  return total

/-- The exact remainder of `chunks` after its first `written` bytes: the remaining zero-length chunks are kept
and only the chunk the prefix ended inside is sliced. -/
private def chunksAfterPrefix (chunks : Array ByteArray) (written : Nat) : Array ByteArray := Id.run do
  let mut rest : Array ByteArray := #[]
  let mut skip := written
  let mut cutting := true
  for c in chunks do
    let n := c.size
    if cutting then
      if skip >= n then
        skip := skip - n
      else
        cutting := false
        rest := rest.push (c.extract skip n)
        skip := 0
    else
      rest := rest.push c
  return rest

/-- The typed refusal of the owner-lane check for a direct pinned send, with the same text the existing engine
reports. -/
private def ownerLaneRefusalError (pc : PinnedConn) (what : String)
    (lane? : Option (Sched.Executor.OwnerToken × Nat)) : Option LeanIn.Net.Error :=
  let env := PinnedConn.envOf pc
  match lane? with
  | none => some (.io (toString (laneRefusal what none env.owner)))
  | some lane =>
      if laneOwns (some lane) env.executorToken env.owner then none
      else some (.io (toString (laneRefusal what (some lane) env.owner)))

/-- The shared arbitration for one plain machine-awaitable pinned write: owner-lane check, empty-payload
no-op, stopped-owner registration, one ticketed write submission through `submit`, and first-wins
settlement of write completion, owner close and context cancellation on the connection owner lane. -/
private def sendAsyncCore (pc : PinnedConn) (what : String) (empty : Bool)
    (submit : (Except IO.Error Unit → IO Unit) → IO (IO Unit)) :
    Task.EAsync LeanIn.Net.Error Unit :=
  ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ctx.currentOwnerLane? with
    | none =>
        k (.error (.io (toString (laneRefusal what none env.owner)))) ctx
    | some lane =>
        if !laneOwns (some lane) env.executorToken env.owner then
          k (.error (.io (toString (laneRefusal what (some lane) env.owner)))) ctx
        else if empty then
          k (.ok ()) ctx
        else
          let armingTid := (← IO.getTID).toNat
          let state ← Std.Mutex.new ({ armingTid := armingTid } : SendAsyncArbState)
          let cv ← Std.Condvar.new
          let cleanupAll : IO Unit := do
            -- Never take cleanup refs while the arming thread is still recording them.
            state.atomicallyOnce cv
              (pred := do return (← get).armed)
              (k := pure ())
            let claimed : Option SendAsyncCleanupRefs ← state.atomically do
              let s ← get
              if s.cleanupStarted || s.cleanupDone then
                return none
              else
                set { s with cleanupStarted := true,
                             withdrawWrite := none, cancelWatch := none }
                return some { withdrawWrite := s.withdrawWrite
                              cancelWatch := s.cancelWatch }
            match claimed with
            | none =>
                state.atomicallyOnce cv
                  (pred := do return (← get).cleanupDone)
                  (k := pure ())
            | some refs =>
                try
                  let mut acts : List (IO Unit) := []
                  match refs.withdrawWrite with
                  | some withdraw => acts := acts ++ [withdraw]
                  | none => pure ()
                  match refs.cancelWatch with
                  | some (tok, id) => acts := acts ++ [Leaf.unwatchCancel tok id]
                  | none => pure ()
                  let failure ← IO.mkRef (none : Option IO.Error)
                  for act in acts do
                    try act
                    catch e =>
                      match ← failure.get with
                      | none => failure.set (some e)
                      | some _ => pure ()
                  match ← failure.get with
                  | some e => throw e
                  | none => pure ()
                finally
                  state.atomically do
                    set { (← get) with cleanupDone := true }
                    cv.notifyAll
          let publish (outcome : SendAsyncOutcome) (ctx' : Task.Ctx) : IO Unit := do
            let first ← state.atomically do
              let s ← get
              if s.published then return false
              set { s with published := true }
              return true
            if first then k outcome ctx' else pure ()
          let closedItem : Task.Item :=
            Task.Item.ofIndexed none (fun i => do
              cleanupAll
              publish (.error .closed) (ctx.rebind i))
          match ← env.onStopItem closedItem with
          | none =>
              k (.error .closed) ctx
          | some stopId =>
              let settlePending : IO Unit := do
                let claimed? : Option SendAsyncOutcome ← state.atomically do
                  let s ← get
                  match s.pending with
                  | some outcome =>
                      if s.armed && !s.settling && !s.settled then
                        set { s with settling := true }
                        return some outcome
                      else
                        return none
                  | none => return none
                match claimed? with
                | none => pure ()
                | some outcome =>
                    try
                      cleanupAll
                      let item : Task.Item :=
                        Task.Item.ofIndexed none (fun i => publish outcome (ctx.rebind i))
                      let _ ← env.commitStopOwner stopId item
                      pure ()
                    finally
                      state.atomically do
                        set { (← get) with settled := true }
                        cv.notifyAll
              let waitSettled : IO Unit := do
                let done? ← state.atomically do return (← get).settled
                if !done? then
                  state.atomicallyOnce cv
                    (pred := do return (← get).settled)
                    (k := pure ())
              let recordWriteWinner (outcome : SendAsyncOutcome) : IO Unit := do
                let tid := (← IO.getTID).toNat
                let first ← state.atomically do
                  let s ← get
                  if s.pending.isSome then return false
                  set { s with pending := some outcome }
                  return true
                if !first then return ()
                let s ← state.atomically do return (← get)
                if !s.armed && tid != s.armingTid then
                  state.atomicallyOnce cv
                    (pred := do return (← get).armed)
                    (k := pure ())
                if s.armed || tid != s.armingTid then
                  settlePending
                  waitSettled
              let recordCancelWinner : IO Unit := do
                let tid := (← IO.getTID).toNat
                let first ← state.atomically do
                  let s ← get
                  if s.pending.isSome then return false
                  set { s with pending := some (.error .cancelled) }
                  return true
                let s ← state.atomically do return (← get)
                if !s.armed && tid == s.armingTid then
                  -- A cancellation observed synchronously while the arming thread is still recording its
                  -- actions: that thread settles the recorded winner before the sendAsync step returns.
                  pure ()
                else
                  if !s.armed then
                    state.atomicallyOnce cv
                      (pred := do return (← get).armed)
                      (k := pure ())
                  if first then settlePending
                  -- A cancellation observer invoked off the arming thread returns only after the winner's
                  -- cleanup and commit attempt have completed, including when the write already claimed pending.
                  waitSettled
              let armFailure : Option IO.Error ←
                try
                  let withdraw ←
                    submit (fun r =>
                      recordWriteWinner (match r with
                        | .ok _ => .ok ()
                        | .error e => .error (.io (toString e))))
                  state.atomically do
                    set { (← get) with withdrawWrite := some withdraw }
                  match ← Leaf.watchCancel ctx.cancel recordCancelWinner with
                  | some id =>
                      state.atomically do
                        set { (← get) with cancelWatch := some (ctx.cancel, id) }
                  | none => pure ()
                  pure none
                catch e =>
                  pure (some e)
              state.atomically do
                let s ← get
                let s :=
                  match armFailure with
                  | some e =>
                      if s.pending.isNone then
                        { s with pending := some (.error (.io (toString e))) }
                      else s
                  | none => s
                set { s with arming := false, armed := true }
                cv.notifyAll
              settlePending
              let pendingNow ← state.atomically do return (← get).pending.isSome
              if pendingNow then waitSettled⟩

/-- **A plain machine-awaitable send over a pinned connection.** One write is submitted through
`Io.sendWithdrawable`, and the outcome is typed: `.ok ()` means the whole buffer was accepted and written (no
short-write count in success), `.error (.io ...)` is a raw write or loop failure, registration-ticket
exhaustion, a refused submission, or a foreign/absent-lane refusal (reported before any socket submission),
`.error .closed` is the owner-stop settlement (owner executor stopped, stop registration refused, or
registered closed settlement published), an explicit `PinnedConn.close` on a live owner followed by `sendAsync`
reports `.error (.io detail)` with non-empty carrier detail, and `.error .cancelled` is the cancellation of the
operation context's token. An empty buffer (`data.size = 0`) settles `.ok ()` once on the calling
owner-lane step without submitting a socket write or registering a stop settlement; the owner-lane check runs
first, so an absent or foreign lane still refuses before any no-op success. There is no Clock, no deadline, no
timer and no per-call control; `.deadline` and `.busy` are not produced. Each call is one submission in program
order, with no hidden coalescing, retry or resend.

The closed settlement item is registered before the write is submitted, so no close can fire without taking
the registration; a refused registration settles `.error .closed` inline without submitting a write. Write
completion, owner-stop settlement and context cancellation are arbitrated first-wins under one private
mutex/condvar state. The single winner withdraws the Lean write registration exactly once, detaches the
cancellation observer registered through `Leaf.watchCancel`, retires the stop registration on an accepted
`env.commitStopOwner`, and publishes once on the connection owner lane. A refused commit means the owner stop section
already owns settlement, so the registered closed item cleans up and publishes `.error .closed` on the owner
lane; late write completions, late close candidates and late cancellation are inert and never cause a second
settlement or a resend.

**Limit:** withdrawing this operation's Lean registration makes its completion inert, but a native libuv write
request already accepted by a loop cannot be recalled; the shim owns a copy of the bytes, so the caller's
buffer may be dropped immediately, and a peer may still receive bytes submitted before close or cancellation
while the withdrawn continuation settles once and later completions are discarded.

**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendAsync (pc : PinnedConn) (data : ByteArray) :
    Task.EAsync LeanIn.Net.Error Unit :=
  sendAsyncCore pc "PinnedConn.sendAsync" (data.size == 0)
    (fun resume => Io.sendWithdrawable (PinnedConn.raw pc) data resume)

/-- **A plain machine-awaitable vectored send over a pinned connection.** One vectored write of all chunks is
submitted through `Io.sendAllWithdrawable`, and the outcome is typed: `.ok ()` means every chunk was accepted
and written in array order as one submission (no short-write count in success), `.error (.io ...)` is a raw
write or loop failure, registration-ticket exhaustion, a refused submission, or a foreign/absent-lane refusal
(reported before any socket submission), `.error .closed` is the owner-stop settlement (owner executor stopped,
stop registration refused, or registered closed settlement published), an explicit `PinnedConn.close` on a live
owner followed by `sendAllAsync` reports `.error (.io detail)` with non-empty carrier detail, and
`.error .cancelled` is the cancellation of the operation context's token. An empty chunks array
(`chunks.size = 0`) settles `.ok ()` once on the calling owner-lane step without submitting a socket write or
registering a stop settlement; the owner-lane check runs first, so an absent or foreign lane still refuses
before any no-op success. A non-empty array of zero-length buffers follows the normal write path. There is no
Clock, no deadline, no timer and no per-call control; `.deadline` and `.busy` are not produced. Each call is one
submission in program order, with no hidden coalescing, retry or resend.

The closed settlement item is registered before the write is submitted, so no close can fire without taking
the registration; a refused registration settles `.error .closed` inline without submitting a write. Write
completion, owner-stop settlement and context cancellation are arbitrated first-wins under one private
mutex/condvar state. The single winner withdraws the Lean write registration exactly once, detaches the
cancellation observer registered through `Leaf.watchCancel`, retires the stop registration on an accepted
`env.commitStopOwner`, and publishes once on the connection owner lane. A refused commit means the owner stop section
already owns settlement, so the registered closed item cleans up and publishes `.error .closed` on the owner
lane; late write completions, late close candidates and late cancellation are inert and never cause a second
settlement or a resend.

**Limit:** withdrawing this operation's Lean registration makes its completion inert, but a native libuv write
request already accepted by a loop cannot be recalled; the shim owns a copy of the chunks, so the caller's
buffers may be dropped immediately, and a peer may still receive bytes submitted before close or cancellation
while the withdrawn continuation settles once and later completions are discarded.

**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def sendAllAsync (pc : PinnedConn) (chunks : Array ByteArray) :
    Task.EAsync LeanIn.Net.Error Unit :=
  sendAsyncCore pc "PinnedConn.sendAllAsync" (chunks.size == 0)
    (fun resume => Io.sendAllWithdrawable (PinnedConn.raw pc) chunks resume)

/-- **Send one buffer directly in a pinned step.** Runs inline in the calling `Pinned` step on the connection's
owner lane — no `placeOn`, no compiled machine, no `awaitOp` and no `Join` cell or task await — and returns the
typed outcome as a value: `.ok ()` means the whole buffer was written in one submission in program order (no
short-write count in success); `.error (.io ...)` is a raw write or loop failure, registration-ticket
exhaustion, a refused submission, or a foreign/absent-lane refusal (reported before any socket submission);
`.error .closed` is the owner-stop settlement (the owner executor stopped, the owner stop registration was
refused before submission, or the registered closed settlement was published); an explicit `PinnedConn.close` on
a live owner executor followed by this operation reports `.error (.io detail)` with non-empty carrier detail
rather than `.closed`; and `.error .cancelled` is the cancellation of the operation context's token. An empty
buffer (`data.size = 0`) settles `.ok ()` once on the calling owner-lane step as an explicit no-op after the
owner-lane check, without submitting a socket write or registering a stop settlement; the owner-lane check runs
first, so an absent or foreign lane still refuses before any no-op success. There is no Clock, no deadline, no
timer and no per-call control; `.deadline` and `.busy` are not produced. Each call is one submission in program
order, with no hidden coalescing, reordering, retry or resend.

The closed settlement item is registered before the write is submitted, so no close can fire without taking the
registration; a refused registration settles `.error .closed` inline without submitting a write. Write
completion, owner-stop settlement and context cancellation are arbitrated first-wins, and the single winner
withdraws the Lean write registration, detaches the cancellation observer, retires the stop registration and
settles once on the connection owner lane; late write completions, late close candidates and late cancellation
are inert and never cause a second settlement or a resend.

**Limit:** the owner-lane eager path uses one synchronous owner-thread borrowed `uv_try_write` with no copy
on full eager success, no per-send stop registration/mutex/wake, and any decline or partial-prefix remainder
falls back to the existing shim-owned copy path (WH7 unchanged); accepted native bytes or prefixes are
non-recallable and a peer may still receive submitted bytes before close or cancellation; there is no
lossless-cancelable write promise, no general zero-copy or async-borrow promise and no general weak-memory proof.

**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def sendOnDeliverRoute (pc : PinnedConn) (data : ByteArray) :
    Pinned (Except LeanIn.Net.Error Unit) :=
  Pinned.ofRun fun _ => ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ownerLaneRefusalError pc "PinnedConn.sendOnDeliverRoute" ctx.currentOwnerLane? with
    | some err => k (.ok (.error err)) ctx
    | none =>
        if data.size == 0 then
          k (.ok (.ok ())) ctx
        else if ← eagerSendGateOpen pc env ctx then
          let plan := Io.ownerWritePlan (PinnedConn.raw pc)
          match ← plan.runBytes data with
          | .declined =>
              (sendAsyncCore pc "PinnedConn.sendOnDeliverRoute" false
                (fun resume => Io.sendWithdrawable (PinnedConn.raw pc) data resume)).step
                (fun outcome ctx' => k (.ok outcome) ctx') ctx
          | .failed e =>
              k (.ok (.error (.io (toString e)))) ctx
          | .written n =>
              if n == data.size then
                k (.ok (.ok ())) ctx
              else
                let rest := data.extract n data.size
                (sendAsyncCore pc "PinnedConn.sendOnDeliverRoute" false
                  (fun resume => Io.sendWithdrawable (PinnedConn.raw pc) rest resume)).step
                  (fun outcome ctx' => k (.ok outcome) ctx') ctx
        else
          (sendAsyncCore pc "PinnedConn.sendOnDeliverRoute" false
            (fun resume => Io.sendWithdrawable (PinnedConn.raw pc) data resume)).step
            (fun outcome ctx' => k (.ok outcome) ctx') ctx⟩

/-- **Send several buffers as one write, directly in a pinned step.** Runs inline in the calling `Pinned` step
on the connection's owner lane — no `placeOn`, no compiled machine, no `awaitOp` and no `Join` cell or task
await — and returns the typed outcome as a value: `.ok ()` means every chunk was written in array order as one
submission (no short-write count in success); `.error (.io ...)` is a raw write or loop failure,
registration-ticket exhaustion, a refused submission, or a foreign/absent-lane refusal (reported before any
socket submission); `.error .closed` is the owner-stop settlement (the owner executor stopped, the owner stop
registration was refused before submission, or the registered closed settlement was published); an explicit
`PinnedConn.close` on a live owner executor followed by this operation reports `.error (.io detail)` with
non-empty carrier detail rather than `.closed`; and `.error .cancelled` is the cancellation of the operation
context's token. An empty chunks array (`chunks.size = 0`) settles `.ok ()` once on the calling owner-lane step
as an explicit no-op after the owner-lane check, without submitting a socket write or registering a stop
settlement; the owner-lane check runs first, so an absent or foreign lane still refuses before any no-op
success. A non-empty array of zero-length buffers follows the normal write path. There is no Clock, no
deadline, no timer and no per-call control; `.deadline` and `.busy` are not produced. Each call is one
submission in program order, with no hidden coalescing, reordering, retry or resend.

The closed settlement item is registered before the write is submitted, so no close can fire without taking the
registration; a refused registration settles `.error .closed` inline without submitting a write. Write
completion, owner-stop settlement and context cancellation are arbitrated first-wins, and the single winner
withdraws the Lean write registration, detaches the cancellation observer, retires the stop registration and
settles once on the connection owner lane; late write completions, late close candidates and late cancellation
are inert and never cause a second settlement or a resend.

**Limit:** the owner-lane eager path uses one synchronous owner-thread borrowed `uv_try_writev` with no copy
on full eager success, no per-send stop registration/mutex/wake, and any decline or partial-prefix remainder
falls back to the existing shim-owned copy path (WH7 unchanged); accepted native bytes or prefixes are
non-recallable and a peer may still receive submitted bytes before close or cancellation; there is no
lossless-cancelable write promise, no general zero-copy or async-borrow promise and no general weak-memory proof.

**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def sendAllOnDeliverRoute (pc : PinnedConn) (chunks : Array ByteArray) :
    Pinned (Except LeanIn.Net.Error Unit) :=
  Pinned.ofRun fun _ => ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ownerLaneRefusalError pc "PinnedConn.sendAllOnDeliverRoute" ctx.currentOwnerLane? with
    | some err => k (.ok (.error err)) ctx
    | none =>
        if chunks.size == 0 then
          k (.ok (.ok ())) ctx
        else if ← eagerSendGateOpen pc env ctx then
          let plan := Io.ownerWritePlan (PinnedConn.raw pc)
          match ← plan.runChunks chunks with
          | .declined =>
              (sendAsyncCore pc "PinnedConn.sendAllOnDeliverRoute" false
                (fun resume => Io.sendAllWithdrawable (PinnedConn.raw pc) chunks resume)).step
                (fun outcome ctx' => k (.ok outcome) ctx') ctx
          | .failed e =>
              k (.ok (.error (.io (toString e)))) ctx
          | .written n =>
              if n == chunksTotalBytes chunks then
                k (.ok (.ok ())) ctx
              else
                let rest := chunksAfterPrefix chunks n
                (sendAsyncCore pc "PinnedConn.sendAllOnDeliverRoute" false
                  (fun resume => Io.sendAllWithdrawable (PinnedConn.raw pc) rest resume)).step
                  (fun outcome ctx' => k (.ok outcome) ctx') ctx
        else
          (sendAsyncCore pc "PinnedConn.sendAllOnDeliverRoute" false
            (fun resume => Io.sendAllWithdrawable (PinnedConn.raw pc) chunks resume)).step
            (fun outcome ctx' => k (.ok outcome) ctx') ctx⟩

/-- **Receive on the connection's delivery route, pinned.** End of stream is `none`, which is not a failure. The completion follows the
connection's recorded delivery route (`Conn.deliver`): the accepting worker's pinned lane for a
`Runtime.serveGroupCarriers` connection, and inline on the delivering loop thread when no route is recorded (the
legacy client shape). When the owner route is live and the explicit close flag is unset, the owner-lane path
first attempts one synchronous take of already-buffered bytes or repeatable end of stream: `.ok (some bytes)`
data and `.ok none` end of stream settle inline in this step without submitting a read; a declined take or a
closed gate runs the `Io.recvRaw` callback path below unchanged. A clean end of stream records the readiness
half-close flag and a reset-class failure records the readiness reset flag. This does not use the awaited
`Join`-cell path. Nothing wider is promised: no owner placement independent of the recorded serving route, no
claim about reuseport route selection or distribution, and no owner check beyond `requireOwner`'s existing
step-identity discipline. A raw failure is delivered as an error through the pinned error channel (catchable
with `Pinned.handle`), not as a success-type value. This operation is additive; `Io.recvRaw` and every existing
`PinnedConn` operation keep their signatures and behavior.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recvOnDeliverRoute (pc : PinnedConn) (size : UInt64 := 65536) : Pinned (Option ByteArray) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.recvOnDeliverRoute"
    ⟨fun k ctx => do
      if ← eagerRecvGateOpen pc env none then
        match ← takeLookahead pc size with
        | some bytes => return (← k (.ok (some bytes)) ctx)
        | none =>
          match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
          | .data bytes => return (← k (.ok (some bytes)) ctx)
          | .eof => do
              markReadinessHalfClosed pc
              return (← k (.ok none) ctx)
          | .declined => pure ()
      else pure ()
      Io.recvRaw (PinnedConn.raw pc) size fun r => do
        match r with
        | .ok none => markReadinessHalfClosed pc
        | .error e => noteReadinessIoFailure pc (toString e)
        | _ => pure ()
        k r ctx⟩

/-- Deliver a deadline receive's read outcome — `none` for a deadline, `some (.ok ...)` for a read result and
`some (.error ...)` for a failure — through the readiness annotation and the Option-shaped contract: a clean end
of stream records the readiness half-close flag and a reset-class failure records the readiness reset flag. -/
private def deliverTimeoutOutcome (pc : PinnedConn)
    (k : Except IO.Error (Option (Option ByteArray)) → Task.Ctx → IO Unit) (ctx : Task.Ctx)
    (r : Option (Except IO.Error (Option ByteArray))) : IO Unit := do
  match r with
  | some (.ok none) => markReadinessHalfClosed pc
  | some (.error e) => noteReadinessIoFailure pc (toString e)
  | _ => pure ()
  k (match r with
    | none => .ok none
    | some (.ok data) => .ok (some data)
    | some (.error e) => .error e) ctx

/-- **Receive with a deadline, pinned.** `none` when the deadline elapses first; `some result` for the read's
own outcome. The timer belongs to the caller's clock, as `Io.recvTimeoutRaw` specifies, and the read's
completion and the expiry race under that operation's first-wins guard. When the owner route is live and the
connection-closed flag is unset, the owner-lane path drains pending lookahead first and, when it is empty,
attempts one synchronous owner-buffered take: buffered data settles inline as `.ok (some (some bytes))`,
repeatable end of stream marks the readiness half-close flag and settles inline as `.ok (some none)`, and only a
declined take runs the timed seam below unchanged (so a silent connection still arms its deadline through
`schedule`). A timed completion's clean end of stream marks the readiness half-close flag and a reset-class
failure marks the readiness reset flag.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recvTimeout (pc : PinnedConn) (clock : Clock) (d : Std.Time.Millisecond.Offset)
    (size : UInt64 := 65536) : Pinned (Option (Option ByteArray)) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.recvTimeout"
    ⟨fun k ctx => do
      if ← eagerRecvGateOpen pc env none then
        match ← takeLookahead pc size with
        | some bytes => return (← deliverTimeoutOutcome pc k ctx (some (.ok (some bytes))))
        | none =>
          match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
          | .data bytes => return (← deliverTimeoutOutcome pc k ctx (some (.ok (some bytes))))
          | .eof => return (← deliverTimeoutOutcome pc k ctx (some (.ok none)))
          | .declined => pure ()
      else pure ()
      Io.recvTimeoutRaw (PinnedConn.raw pc) clock.schedule d size
        (fun r => deliverTimeoutOutcome pc k ctx r)⟩

/-- **Receive with a deadline armed after the read is submitted, pinned.** `none` when the deadline elapses
first; `some result` for the read's own outcome (end of stream is `some none`, not a failure). The deadline is
armed only after the read submission is admitted, and a refused or unavailable submission is delivered as an
error through the pinned error channel (catchable with `Pinned.handle`) with no timer armed. Both the read
completion and the expiry follow the connection's recorded delivery route (`Conn.deliver` for the loop-made
completion, `Conn.deliverForeign` with typed foreign admission for the off-loop timer fire): the accepting
worker's pinned lane for a `Runtime.serveGroupCarriers` connection, and inline on the delivering thread when no
route is recorded (the legacy client shape). No owner placement independent of the recorded serving route, no
reuseport route-selection or distribution claim, and no owner check beyond `requireOwner`'s existing
step-identity discipline is promised. When the owner route is live and the connection-closed flag is unset, the
owner-lane path drains pending lookahead first and, when it is empty, attempts one synchronous owner-buffered
take: buffered data settles inline as `.ok (some (some bytes))`, repeatable end of stream marks the readiness
half-close flag and settles inline as `.ok (some none)`, and only a declined take runs the timed seam below
unchanged (so a silent connection still arms its deadline through `schedule`). A timed completion's clean end of
stream marks the readiness half-close flag and a reset-class failure marks the readiness reset flag. This
operation and its `Io` seam are additive; `Io.recvTimeoutRaw`, `PinnedConn.recvTimeout` and every other existing
operation keep their signatures and behavior.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recvTimeoutAfterSubmit (pc : PinnedConn)
    (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (size : UInt64 := 65536) :
    Pinned (Option (Option ByteArray)) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.recvTimeoutAfterSubmit"
    ⟨fun k ctx => do
      if ← eagerRecvGateOpen pc env none then
        match ← takeLookahead pc size with
        | some bytes => return (← deliverTimeoutOutcome pc k ctx (some (.ok (some bytes))))
        | none =>
          match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
          | .data bytes => return (← deliverTimeoutOutcome pc k ctx (some (.ok (some bytes))))
          | .eof => return (← deliverTimeoutOutcome pc k ctx (some (.ok none)))
          | .declined => pure ()
      else pure ()
      Io.recvTimeoutAfterSubmitWithCompletion (PinnedConn.raw pc) schedule d size
        (fun r => deliverTimeoutOutcome pc k ctx r)⟩

/-- **Receive with a registration acknowledgement, pinned.** `onRegistered` runs after the read's partition
entry exists and its native submission was accepted, and before the read parks (the `recvCore` ordering); the
callback receives only that acknowledgement — no task, cell, token, context or route is exposed. End of stream
is `none`, which is not a failure. The completion takes the awaited `Join`-cell delivery path, as `recv` does:
the connection's recorded delivery route (the accepting worker's pinned lane for a
`Runtime.serveGroupCarriers` connection, inline on the delivering loop thread when no route is recorded — the
legacy client shape). Nothing wider is promised: no owner placement independent of the recorded serving route,
no reuseport route-selection or distribution claim, and no owner check beyond `requireOwner`'s existing
step-identity discipline. A raw failure is delivered as an error through the pinned error channel (catchable
with `Pinned.handle`), not as a success-type value. This operation is additive; `Io.recvOnRegistered` and every
existing `PinnedConn` operation keep their signatures and behavior. A clean end of stream records the readiness
half-close flag and a reset-class failure records the readiness reset flag.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def recvOnRegistered (pc : PinnedConn) (size : UInt64 := 65536) (onRegistered : IO Unit) :
    Pinned (Option ByteArray) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.recvOnRegistered"
    ⟨fun k ctx => do
      if ← eagerRecvGateOpen pc env none then
        match ← takeLookahead pc size with
        | some bytes =>
            onRegistered
            return (← k (.ok (some bytes)) ctx)
        | none => pure ()
      else pure ()
      (Io.recvOnRegistered (PinnedConn.raw pc) size onRegistered).step
        (fun r ctx' => do
          match r with
          | .ok none => markReadinessHalfClosed pc
          | .error e => noteReadinessIoFailure pc (toString e)
          | _ => pure ()
          k r ctx') ctx⟩

/-- The peer's address, read-only and pinned, when the shim can report it.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def peerAddr (pc : PinnedConn) : Pinned (Option Std.Net.SocketAddress) :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.peerAddr"
    monadLift (LeanIn.Runtime.peerAddr (PinnedConn.raw pc))

/-- Send one buffer on the connection, pinned.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def send (pc : PinnedConn) (data : ByteArray) : Pinned Unit :=
  Pinned.ofRun fun _ => ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ctx.currentOwnerLane? with
    | none => k (.error (laneRefusal "PinnedConn.send" none env.owner)) ctx
    | some lane =>
        if !laneOwns (some lane) env.executorToken env.owner then
          k (.error (laneRefusal "PinnedConn.send" (some lane) env.owner)) ctx
        else if ← eagerSendGateOpen pc env ctx then
          let plan := Io.ownerWritePlan (PinnedConn.raw pc)
          match ← plan.runBytes data with
          | .declined => (Io.send (PinnedConn.raw pc) data).step k ctx
          | .failed e => k (.error e) ctx
          | .written n =>
              if n == data.size then
                k (.ok ()) ctx
              else
                (Io.send (PinnedConn.raw pc) (data.extract n data.size)).step k ctx
        else
          (Io.send (PinnedConn.raw pc) data).step k ctx⟩

/-- Send several buffers **as one write** on the connection, pinned.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def sendAll (pc : PinnedConn) (data : Array ByteArray) : Pinned Unit :=
  Pinned.ofRun fun _ => ⟨fun k ctx => do
    let env := PinnedConn.envOf pc
    match ctx.currentOwnerLane? with
    | none => k (.error (laneRefusal "PinnedConn.sendAll" none env.owner)) ctx
    | some lane =>
        if !laneOwns (some lane) env.executorToken env.owner then
          k (.error (laneRefusal "PinnedConn.sendAll" (some lane) env.owner)) ctx
        else if ← eagerSendGateOpen pc env ctx then
          let plan := Io.ownerWritePlan (PinnedConn.raw pc)
          match ← plan.runChunks data with
          | .declined => (Io.sendAll (PinnedConn.raw pc) data).step k ctx
          | .failed e => k (.error e) ctx
          | .written n =>
              if n == chunksTotalBytes data then
                k (.ok ()) ctx
              else
                (Io.sendAll (PinnedConn.raw pc) (chunksAfterPrefix data n)).step k ctx
        else
          (Io.sendAll (PinnedConn.raw pc) data).step k ctx⟩

/-- Shut down the write side of the connection, pinned. This is the owner-gated, idempotent write-side
half-close inherited from `Io.shutdown`'s per-connection lifecycle: the first call submits the native shutdown
and later calls join or report its retained outcome without a second submission, a connection closed through an
accepted close submission refuses with the typed closed `IO.Error`, and `PinnedConn.recv`/`recv?`/`recvWith?`
stay usable while `PinnedConn.send`/`sendAll` refuse writes through the write-phase check. A finish-incapable connection refuses with `connFinishUnsupportedError` before any lifecycle-state change or native submission, leaving the connection unchanged so ordinary I/O remains subject to that descriptor's direction; a TCP `PinnedConn` is finish-capable. After `Io.shutdown` succeeds on the owner lane this records the connection's write-shutdown flag release; a failed or refused shutdown, including the finish-incapable refusal, leaves it false, while a repeated successful shutdown keeps it true. `PinnedConn.close`
remains the full release.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def shutdown (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.shutdown"
    Io.shutdown (PinnedConn.raw pc)
    monadLift (markFlag (PinnedConn.toImpl pc).writeShutdownFlag)

/-- Close the connection's socket, pinned. A handler usually leaves the close to the serving route, which
closes the connection when the body is done; this is for a body that closes earlier. After `Io.close` succeeds
this records the connection-closed flag and the connection-private explicit-close flag read by
`PinnedConnReadiness.closed` and the readiness close classification; owner stop and route teardown do not set the
explicit-close flag.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def close (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun _ => do
    PinnedConn.requireOwner pc "PinnedConn.close"
    monadLift (Io.close (PinnedConn.raw pc))
    monadLift (PinnedConn.markClosed pc)
    monadLift (PinnedConn.markExplicitClosed pc)

/-- **The pinned stream dictionary over a `PinnedConn`.** Each field is the landed owner-gated operation
verbatim: `read` is `PinnedConn.recv`, `recv?` is `some (PinnedConn.recv?)` — the stop-raced receive settled
against the owner executor's close — `write` is `PinnedConn.send` reporting the whole buffer because native TCP
writes are unbuffered, `flush` completes without a socket operation, `close` is `PinnedConn.close`, and `finish?`
is `some (fun pc => PinnedConn.shutdown pc)`, the owner-gated idempotent write-side half-close over a finish-capable TCP connection. The dictionary
adds no guard, no completion route and no monad crossing; each field refuses and resumes exactly as its direct
operation does. -/
def stream : PinnedStream PinnedConn where
  read  := fun pc size => recv pc size
  recv? := some (fun pc size => PinnedConn.recv? pc size)
  write := fun pc bytes => do send pc bytes; pure bytes.size
  flush := fun _ => Pinned.ret ()
  close := fun pc => close pc
  finish? := some (fun pc => PinnedConn.shutdown pc)

/-- The loop that currently owns the connection, read-only, pinned: the accepting loop before a move and the target loop after one. It is a loop's identity, not a worker index.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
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
same capability with the lane-rechecked owner-origin spelling: the registration is retired and the item placed
on the owner's pinned lane in one transition while the close is open (lane-only with no wake on the registered
owner lane, foreign fallback with wake on any other thread), and a refused commit means the stop section has
already placed the closed item. A
completion that wins the registration publishes its outcome before it commits, so a stop that takes the
registration in that race still settles the step with the effect's own outcome rather than the closed error.
Either way exactly one item settles the step, on the carrier that owns the connection, so an effect a timer or
another carrier completes still resumes there. A completion whose registration was refused because the close had
already published is delivered in place instead: no lane route outlives the close, and dropping it would strand
the step. The first completion wins and later ones are dropped.

Only a connection a pinned serving route admitted is accepted: the running step must be the connection's
owner, and an unknown or different step worker is refused through the pinned error channel before `register`
runs. The registration receives a callback and nothing else — no task, cell, token, context or route is
exposed.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def awaitLeaf {α : Type} (pc : PinnedConn)
    (register : (LeafResult α → IO Unit) → IO Unit) : Pinned (LeafResult α) :=
  Pinned.ofRun fun env => do
    PinnedConn.requireOwner pc "PinnedConn.awaitLeaf"
    ⟨fun k ctx => do
      let ctxLocal : Task.Ctx := { ctx with «local» := env.«local» }
      let done ← AtomicUInt64.new 0
      let produced ← Std.Mutex.new (none : Option (LeafResult α))
      let firstOnly (deliver : IO Unit) : IO Unit := do
        if (← AtomicUInt64.fetchAddRelaxed done 1) == 0 then deliver
      -- A stop that takes the registration while the effect is completing would otherwise deliver the closed
      -- error for an effect whose outcome is already in hand. The first completion publishes its outcome here
      -- before it commits, and the stop's closed item delivers that outcome when it finds one.
      let closedItem : Task.Item :=
        Task.Item.ofDeferred ctxLocal fun ctx' => do
          match ← produced.atomically do pure (← get) with
          | some outcome => k (.ok outcome) ctx'
          | none         => k (.error closedError) ctx'
      match ← env.onStopItem closedItem with
      | some stopId =>
          let resume (outcome : LeafResult α) : IO Unit :=
            firstOnly do
              produced.atomically do set (some outcome)
              let item : Task.Item := Task.Item.ofDeferred ctxLocal fun ctx' => k (.ok outcome) ctx'
              -- The accepted commit takes the lane-only no-wake push when its calling thread is registered on
              -- the owner lane and the foreign path with readiness, broadcast and the installed carrier-loop
              -- wake otherwise; a refusal means the stop section owns the settlement. This route issues no wake
              -- of its own.
              let _ ← env.commitStopOwner stopId item
              pure ()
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
          register fun outcome => firstOnly (k (.ok outcome) ctxLocal)⟩

end PinnedConn

/-- **The owner-lane delivery capability of a pinned connection.** A value of this structure is obtained by the
pure accessor `PinnedConn.route`; its function fields carry the owner-lane operations a compiled pinned body needs
without adding a new effect verb or awaitability class. The stop verbs and pushes are the connection
environment's recorded owner-lane verbs, the closed error is the one `Pinned.await`, `Pinned.sleep` and
`PinnedConn.awaitLeaf` report, and the context builders produce the operation context of a compiled body from the
per-run bound owner-lane context, with the supplied or bound ambient `Local` carried into the operation
context. -/
structure PinnedConnRoute where
  /-- **Run a body on the connection's owner lane.** The calling step's opaque firing-lane identity must name
  this connection's owner lane (the executor token and normalized worker index together; an absent identity or
  another lane is refused through the pinned error channel). The body's first step is placed on the owner lane
  through `Pinned.placeOn`'s strict settlement protocol, and the fired owner-lane context is bound into the
  `PinnedConn` handed to the body before its first step runs. The result carries `Pinned.placeOn`'s settlements:
  `.ok outcome` with the body's own `Except` outcome, `.error closedError` when the owner's close took the
  settlement, and `.error` naming the strict placement refusal when the owner lane refused the body. -/
  run : {α : Type} → (PinnedConn → Task.EAsync IO.Error α) → Pinned (Except IO.Error α)
  /-- The stable closed error an owner-side settlement reports when the connection owner's executor closed
  before the awaited work settled. -/
  closedError : IO.Error
  /-- Register a settlement item under this connection owner's stop capability, answering its retirement number
  or `none` once the owner's executor has taken its registrations. -/
  onStopItem : Task.Item → BaseIO (Option Nat)
  /-- Retire a stop registration and place a settlement item on the owner's lane in one committed transition,
  refusing once the close owns the settlement. -/
  commitStop : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- The lane-rechecked owner-origin spelling of `commitStop`: it re-checks the calling thread's runtime lane
  registration and, only on the registered owner lane, places the item with the owner's no-readiness,
  no-broadcast push; any other caller falls back to `commitStop`'s foreign transition with its wake. The
  awaited, parked and controlled paths still register and retire their own stop hook; a no-controls
  owner-lane receive may instead settle buffered bytes or end of stream inline without registering, committing
  or waking. -/
  commitStopOwner : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Retire a stop registration whose settlement will be delivered another way. -/
  cancelStop : Nat → IO Unit
  /-- Foreign-safe push onto the connection owner's pinned lane, reporting the executor's admission decision. -/
  admissionPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Foreign-safe push onto a chosen worker's pinned lane of this connection's executor, reporting the
  executor's admission decision. -/
  pinnedPush : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Allocate a fresh cancel token and build the operation context with the given source push. The ambient
  `Local` is the per-run bound context's `«local»` when one is bound, otherwise empty. -/
  newOpCtx : (push : Task.Item → BaseIO Unit) → IO Task.Ctx
  /-- Build the operation context under the given cancel token with the given source push. `resume`, `routeAt`
  and `resumeShared` all relay the source push; the ambient `Local` is the per-run bound context's `«local»`
  when one is bound, otherwise empty. When a per-run owner-lane context is bound, its owner identity state,
  settlement capability, executor token, worker and owner-wake table are carried; without one, the context
  carries the connection environment's executor token, owner worker and foreign-safe pinned-lane table with no
  identity state or settlement capability. -/
  opCtx : (cancel : Task.Cancel) → (push : Task.Item → BaseIO Unit) → Task.Ctx
  /-- **Await an operation and deliver its outcome on the owner lane.** Registers the closed settlement item
  under this connection's owner stop before starting the operation: a refused registration settles the awaiting
  body once inline with `closedError`, while a live registration lets the stop section settle it on the owner
  lane. With a live registration the operation context is built from the per-run bound owner-lane context with a
  fresh cancel token, the supplied `localCtx` as its ambient `Local`, and the source push as its internal route,
  and the operation's completion commits the caller's continuation as an item on the owner lane through the stop
  registration; a refused commit means the stop owns settlement, so no caller code runs on the completing
  carrier. A synchronous start failure retires the registration and rethrows. -/
  awaitOp : {α : Type} → (localCtx : LeanIn.Task.Local) →
    (push : Task.Item → BaseIO Unit) → (op : Task.Async α) →
    (k : α → IO Unit) → (fail : IO.Error → IO Unit) → (abort : IO.Error → IO Unit) → IO Unit
  /-- **Run a one-continuation start whose completion returns to the owner lane.** Registers the closed
  settlement item before calling `start`: a refused registration invokes `abort` with `closedError` inline once,
  while a live registration commits the completion reported to `start`'s continuation as an item on the owner
  lane through the stop registration; a refused commit invokes no caller code. A synchronous start failure
  retires the registration and rethrows. -/
  commitStart : {α : Type} → (abort : IO.Error → IO Unit) →
    (start : (α → IO Unit) → IO Unit) → (k : α → IO Unit) → IO Unit
  /-- **Run a two-continuation start whose done and typed-fail completions return to the owner lane.**
  Registers the closed settlement item before calling `start`: a refused registration invokes `abort` with
  `closedError` inline once, while a live registration commits both continuations supplied to `start` as items
  on the owner lane through the stop registration; a refused commit invokes no caller code. A synchronous start
  failure retires the registration and rethrows. -/
  commitStart2 : {α ε : Type} → (abort : IO.Error → IO Unit) →
    (start : (α → IO Unit) → (ε → IO Unit) → IO Unit) →
    (k : α → IO Unit) → (fail : ε → IO Unit) → IO Unit

/-- Internal compiler-lowering plumbing for an awaited no-controls pinned receive on the carried connection,
with no consumer stability promise. A plan is a pure value whose `run` action attempts one owner-lane buffered
take and otherwise runs the existing awaited operation path unchanged; it exposes no connection representation,
token or mutable capability and is not a consumer effect verb, awaited surface or awaitability row. Generated
lowering applies `run`; ordinary callers use the public receive APIs. -/
structure PinnedConnEagerAwaitPlan where
  /-- Attempt one eager buffered settle and fall back to the existing awaited path. -/
  run : IO Unit

namespace PinnedConn

/-- Build the operation context for an awaited operation of a compiled pinned body. The source push replaces
every scheduling route and the supplied `localCtx` is the ambient `Local`; the owner identity and owner-wake
table come from the per-run bound context when one is present (preserving its bound identity, stop capability,
executor token and wake table), and otherwise from the connection environment's recorded owner worker and
foreign-safe pinned-lane table without claiming a firing identity or a settlement capability. -/
private def buildOpCtx (pc : PinnedConn) (cancel : Task.Cancel)
    (push : Task.Item → BaseIO Unit) (localCtx : LeanIn.Task.Local) : Task.Ctx :=
  let env := PinnedConn.envOf pc
  match PinnedConn.boundCtx? pc with
  | some bound =>
      { bound with
        cancel := cancel
        resume := push
        routeAt := fun _ => push
        resumeShared := push
        resumeSharedAdmission := none
        worker := env.owner
        workerKnown := true
        «local» := localCtx }
  | none =>
      { cancel := cancel
        resume := push
        routeAt := fun _ => push
        resumeShared := push
        resumeSharedAdmission := none
        ownerStop := none
        ownerState := none
        ownerWake := some env.pinnedPush
        executorToken := some env.executorToken
        lifecycle := env.lifecycle
        worker := env.owner
        workerKnown := true
        «local» := localCtx }

/-- The compatibility local for the `opCtx`/`newOpCtx` fields: the per-run bound context's ambient `Local`
when one is bound, otherwise empty. `awaitOp` takes its local explicitly from the compiled pinned body. -/
private def compatLocal (pc : PinnedConn) : LeanIn.Task.Local :=
  match PinnedConn.boundCtx? pc with
  | some bound => bound.«local»
  | none => {}

/-- The closed settlement item a pinned await helper registers: on the owner lane it reports the stable
closed error through the awaiting body's abort destination. -/
private def closedStopItem (abort : IO.Error → IO Unit) : Task.Item :=
  Task.Item.ofAction (abort closedError)

/-- Commit one caller-lane action through the stop registration with the lane-rechecked owner-origin spelling:
an accepted transition retires the registration and queues the action as an item on the owner's lane (lane-only
with no wake when the calling thread is registered on the owner lane, the foreign path with readiness, broadcast
and installed wake otherwise); a refused transition means the stop already owns settlement, so the action is
dropped. -/
private def commitCallerItem (pc : PinnedConn) (stopId : Nat) (act : IO Unit) : IO Unit := do
  let _ ← (PinnedConn.envOf pc).commitStopOwner stopId (Task.Item.ofAction act)
  pure ()

/-- Implementation of `PinnedConnRoute.awaitOp`: register the closed settlement before starting the operation,
build the operation context from the per-run bound owner-lane context and the supplied local, and commit the
continuation to the owner lane on completion. -/
private def pinnedAwaitOp {α : Type} (pc : PinnedConn) (localCtx : LeanIn.Task.Local)
    (push : Task.Item → BaseIO Unit)
    (op : Task.Async α) (k : α → IO Unit) (_fail : IO.Error → IO Unit)
    (abort : IO.Error → IO Unit) : IO Unit := do
  let env := PinnedConn.envOf pc
  match ← env.onStopItem (closedStopItem abort) with
  | none => abort closedError
  | some stopId =>
      try
        let cancel ← Task.Cancel.new
        let opCtx := PinnedConn.buildOpCtx pc cancel push localCtx
        op.step (fun v _ => commitCallerItem pc stopId (k v)) opCtx
      catch e =>
        env.cancelStop stopId
        throw e

/-- Implementation of `PinnedConnRoute.commitStart`: register the closed settlement before starting, and
commit the continuation reported by `start` to the owner lane. -/
private def pinnedCommitStart {α : Type} (pc : PinnedConn)
    (abort : IO.Error → IO Unit) (start : (α → IO Unit) → IO Unit)
    (k : α → IO Unit) : IO Unit := do
  let env := PinnedConn.envOf pc
  match ← env.onStopItem (closedStopItem abort) with
  | none => abort closedError
  | some stopId =>
      try
        start (fun v => commitCallerItem pc stopId (k v))
      catch e =>
        env.cancelStop stopId
        throw e

/-- Implementation of `PinnedConnRoute.commitStart2`: register the closed settlement before starting, and
commit both the done and typed-fail continuations reported by `start` to the owner lane. -/
private def pinnedCommitStart2 {α ε : Type} (pc : PinnedConn)
    (abort : IO.Error → IO Unit)
    (start : (α → IO Unit) → (ε → IO Unit) → IO Unit)
    (k : α → IO Unit) (fail : ε → IO Unit) : IO Unit := do
  let env := PinnedConn.envOf pc
  match ← env.onStopItem (closedStopItem abort) with
  | none => abort closedError
  | some stopId =>
      try
        start (fun v => commitCallerItem pc stopId (k v))
              (fun e => commitCallerItem pc stopId (fail e))
      catch e =>
        env.cancelStop stopId
        throw e

/-- **The owner-lane delivery route of this pinned connection.** A pure accessor: it reads the connection's
private environment and per-run bound context into the function fields of `PinnedConnRoute`. The `run` field
validates the calling step's opaque firing-lane identity against the connection's recorded owner before
delegating placement and settlement, through the connection's own environment, to `Pinned.placeOn`, and binds
the fired owner-lane context into the `PinnedConn` handed to the body. -/
def route (pc : PinnedConn) : PinnedConnRoute :=
  let env := PinnedConn.envOf pc
  { run := fun {α} body =>
      Pinned.ofRun fun callerEnv => do
        PinnedConn.requireOwner pc "PinnedConn.route.run"
        -- The body computation is wrapped so the fired owner-lane context of its first step is bound into the
        -- `PinnedConn` the body is handed there, before that first step runs.
        let bodyAsync : Task.EAsync IO.Error α :=
          ⟨fun k ctx' => (body (PinnedConn.withBoundCtx pc (some ctx'))).step k ctx'⟩
        -- Placement and settlement use this connection's own recorded environment, so a connection from another
        -- connection episode always targets and settles through its own owner lane and stop verbs. The active
        -- local is carried into the body's first-step context from the calling computation's environment.
        Pinned.run (Pinned.placeOn env.owner .strict bodyAsync)
          { env with «local» := callerEnv.«local» }
    closedError := closedError
    onStopItem := env.onStopItem
    commitStop := env.commitStop
    commitStopOwner := env.commitStopOwner
    cancelStop := env.cancelStop
    admissionPush := env.admissionPush
    pinnedPush := env.pinnedPush
    newOpCtx := fun push => do
      let cancel ← Task.Cancel.new
      pure (PinnedConn.buildOpCtx pc cancel push (PinnedConn.compatLocal pc))
    opCtx := fun cancel push =>
      PinnedConn.buildOpCtx pc cancel push (PinnedConn.compatLocal pc)
    awaitOp := fun {α : Type} (localCtx : LeanIn.Task.Local)
        (push : Task.Item → BaseIO Unit) (op : Task.Async α)
        (k : α → IO Unit) (fail : IO.Error → IO Unit) (abort : IO.Error → IO Unit) =>
      pinnedAwaitOp (α := α) pc localCtx push op k fail abort
    commitStart := fun {α : Type} (abort : IO.Error → IO Unit)
        (start : (α → IO Unit) → IO Unit) (k : α → IO Unit) =>
      pinnedCommitStart (α := α) pc abort start k
    commitStart2 := fun {α ε : Type} (abort : IO.Error → IO Unit)
        (start : (α → IO Unit) → (ε → IO Unit) → IO Unit)
        (k : α → IO Unit) (fail : ε → IO Unit) =>
      pinnedCommitStart2 (α := α) (ε := ε) pc abort start k fail }

/-- The strictly lock-free gate for a compiled pinned-body eager awaited receive: the per-run bound owner-lane
context's firing identity owns this connection's recorded lane, the owner route is live and the explicit close
flag is unset. No cancellation token is observed because the awaited operation mints a fresh token only on its
existing fallback path. -/
private def eagerAwaitGateOpen (pc : PinnedConn) : IO Bool := do
  let env := PinnedConn.envOf pc
  let lane? :=
    match PinnedConn.boundCtx? pc with
    | some bound => bound.currentOwnerLane?
    | none => none
  if !laneOwns lane? env.executorToken env.owner then return false
  if !(← env.routeLive) then return false
  if ← PinnedConn.isClosed pc then return false
  return true

/-- Internal compiler-lowering helper only, not a consumer API or awaitability surface: one pure-headed plan
for an awaited `PinnedConn.recvWith?` on the evaluated connection `pc` in a pinned body holding `carried`. Only
when the two name the same connection episode (equal private identity), the controls are default and the carried
connection's gate is open does `run` settle buffered bytes or repeatable end of stream inline on the owner lane,
calling `k` with `.ok (some (some bytes))` or `.ok (some none)`; an identity mismatch, declined take, non-default
controls or closed gate runs the existing compiled `PinnedConnRoute.awaitOp` path through `carried` with the
operation built on `pc` and the supplied `localCtx` as that operation's ambient `Local`. The fallback route and
operation are constructed only when a fallback branch is taken; an eager success evaluates only the gate, the
buffered read and `k`. The eager success creates no cancellation token, stop hook, cancel watch, join cell or
pinned item. -/
def awaitEagerRecvWith? (carried : PinnedConn) (pc : PinnedConn) (clock : Clock)
    (controls : PinnedRecvControls) (localCtx : LeanIn.Task.Local)
    (push : Task.Item → BaseIO Unit)
    (k : Except LeanIn.Net.Error (Option (Option ByteArray)) → IO Unit)
    (fail : IO.Error → IO Unit) (abort : IO.Error → IO Unit) : PinnedConnEagerAwaitPlan :=
  ⟨do
    if PinnedConn.sameIdentity carried pc &&
        controls.deadline.isNone && controls.stop.isNone then
      if ← eagerAwaitGateOpen carried then
        match ← takeLookahead pc controls.size with
        | some bytes => k (.ok (some (some bytes)))
        | none =>
          match ← (Io.ownerBufferedRead (PinnedConn.raw pc) controls.size).run with
          | .data bytes => k (.ok (some (some bytes)))
          | .eof => do
              markReadinessHalfClosed pc
              k (.ok (some none))
          | .declined =>
            (PinnedConn.route carried).awaitOp localCtx push
              (PinnedConn.recvWith? pc clock controls) k fail abort
      else
        (PinnedConn.route carried).awaitOp localCtx push
          (PinnedConn.recvWith? pc clock controls) k fail abort
    else
      (PinnedConn.route carried).awaitOp localCtx push
        (PinnedConn.recvWith? pc clock controls) k fail abort⟩

/-- Internal compiler-lowering helper only, not a consumer API or awaitability surface: one pure-headed plan
for an awaited `PinnedConn.recvAsync` on the evaluated connection `pc` in a pinned body holding `carried`. Only
when the two name the same connection episode (equal private identity) and the carried connection's gate is
open does `run` settle buffered bytes or repeatable end of stream inline on the owner lane, calling `k` with
`.ok (some bytes)` or `.ok none`; an identity mismatch, declined take or closed gate runs the existing compiled
`PinnedConnRoute.awaitOp` path through `carried` with the operation built on `pc` and the supplied `localCtx` as
that operation's ambient `Local`. The fallback route and operation are constructed only when a fallback branch is
taken; an eager success evaluates only the gate, the buffered read and `k`. The eager success creates no
cancellation token, stop hook, cancel watch, mutex, condition variable, join cell or pinned item. -/
def awaitEagerRecvAsync (carried : PinnedConn) (pc : PinnedConn) (size : UInt64)
    (localCtx : LeanIn.Task.Local) (push : Task.Item → BaseIO Unit)
    (k : Except LeanIn.Net.Error (Option ByteArray) → IO Unit)
    (fail : IO.Error → IO Unit) (abort : IO.Error → IO Unit) : PinnedConnEagerAwaitPlan :=
  ⟨do
    if PinnedConn.sameIdentity carried pc then
      if ← eagerAwaitGateOpen carried then
        match ← takeLookahead pc size with
        | some bytes => k (.ok (some bytes))
        | none =>
          match ← (Io.ownerBufferedRead (PinnedConn.raw pc) size).run with
          | .data bytes => k (.ok (some bytes))
          | .eof => do
              markReadinessHalfClosed pc
              k (.ok none)
          | .declined =>
            (PinnedConn.route carried).awaitOp localCtx push (PinnedConn.recvAsync pc size) k fail abort
      else
        (PinnedConn.route carried).awaitOp localCtx push (PinnedConn.recvAsync pc size) k fail abort
    else
      (PinnedConn.route carried).awaitOp localCtx push (PinnedConn.recvAsync pc size) k fail abort⟩

end PinnedConn

/-- The shared short-read collection loop's read-ahead floor, for both readers. -/
private def fillReadAhead : Nat := 4096

/-- **The shared short-read collection loop** behind `BufReader.fill` and `PinnedBufReader.read`. Read
`request` bytes into `acc`, looping over the supplied read while it returns short reads; bytes delivered past
the request are put back through `putBack` for the next read. A completed request returns exactly those bytes;
end of stream returns the bytes collected so far, or `none` when none were collected. The three effects are
parameters, so the loop is monad-generic and neither the landed `ConnectedStream` record nor any dictionary
changes shape. -/
def fillCore {m : Type → Type} [Monad m]
    (read : UInt64 → m (Option ByteArray))
    (takeUnread : Nat → m ByteArray)
    (putBack : ByteArray → m Unit)
    (request : Nat) (acc : ByteArray) : m (Option ByteArray) := do
  let taken ← takeUnread (request - acc.size)
  let filled := acc ++ taken
  if _hfull : request ≤ filled.size then
    return some filled
  else
    let ask : UInt64 := (max (request - filled.size) fillReadAhead).toUInt64
    match ← read ask with
    | none => return (if filled.isEmpty then none else some filled)
    | some chunk =>
        if _hzero : chunk.size = 0 then
          return (if filled.isEmpty then none else some filled)
        else
          let room := request - filled.size
          let n := min room chunk.size
          let consumed := chunk.extract 0 n
          putBack (chunk.extract n chunk.size)
          let next := filled ++ consumed
          if _hnext : request ≤ next.size then
            return some next
          else
            fillCore read takeUnread putBack request next
termination_by request - acc.size
decreasing_by
  have hfilled : filled.size < request := Nat.lt_of_not_le _hfull
  have hacc : acc.size < request := by
    have hle : acc.size ≤ filled.size := by
      have hsz : filled.size = acc.size + taken.size := ByteArray.size_append
      omega
    omega
  have hn : 0 < n := by
    have hroom : 0 < room := Nat.sub_pos_of_lt hfilled
    have hpos : 0 < chunk.size := Nat.pos_of_ne_zero _hzero
    exact Nat.lt_min.mpr ⟨hroom, hpos⟩
  have hcons : consumed.size = n := by
    rw [ByteArray.size_extract]
    have hle : n ≤ chunk.size := Nat.min_le_right room chunk.size
    rw [Nat.min_eq_left hle, Nat.sub_zero]
  have hlt : acc.size < next.size := by
    have hle : acc.size ≤ filled.size := by
      have hsz : filled.size = acc.size + taken.size := ByteArray.size_append
      omega
    have hsz : next.size = filled.size + consumed.size := ByteArray.size_append
    have _hc : 0 < consumed.size := by omega
    omega
  exact Nat.sub_lt_sub_left hacc hlt

/-- **The pinned twin of the buffered reader.** Same shape and retention contract as the landed `BufReader`: it
reads the requested bytes across however many short `PinnedStream.read` calls the stream produces, and keeps
bytes delivered past the request in `unread` for the next read. A reader over a carrier whose write side has
been finished remains readable: finish half-closes only the write direction and leaves the read side and the
handle open. It deliberately offers no cancelable read: no current caller needs a cancelable buffered read, and
a twin over the stream's `recv?` field is a trivial follow-on composition, not part of this reader's contract. -/
structure PinnedBufReader (α : Type) where
  /-- The stream this reader draws bytes from. -/
  stream : PinnedStream α
  /-- The carrier `stream` reads from. -/
  carrier : α
  /-- The one retained suffix: bytes the underlying stream delivered past a caller's request. -/
  unread : IO.Ref ByteArray

/-- File-local: lift an infallible `BaseIO` effect into `Pinned`, through `MonadLift BaseIO (EAsync IO.Error)`. -/
private def pinnedBase {α : Type} (act : BaseIO α) : Pinned α :=
  Pinned.ofRun fun _ => monadLift act

/-- File-local twin of the landed `takeUnread` body, in `Pinned`. -/
private def pinnedTakeUnread {α : Type} (r : PinnedBufReader α) (count : Nat) : Pinned ByteArray :=
  pinnedBase do
    let suffix ← r.unread.get
    let n := min count suffix.size
    r.unread.set (suffix.extract n suffix.size)
    pure (suffix.extract 0 n)

namespace PinnedBufReader

/-- Start a reader over `stream` at `carrier`, with no retained bytes.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def create {α : Type} (stream : PinnedStream α) (carrier : α) :
    Pinned (PinnedBufReader α) :=
  Pinned.ofRun fun _ => do
    let unread ← monadLift (IO.mkRef ByteArray.empty)
    pure { stream, carrier, unread }

/-- The byte-request read, mirroring `BufReader.read`: the request is served from `unread` first, refills loop
over `PinnedStream.read` while it returns short reads, bytes past the request stay in `unread`, and `none` only
when the stream ends with nothing left to return.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def read {α : Type} (r : PinnedBufReader α) (size : UInt64) : Pinned (Option ByteArray) :=
  match size.toNat with
  | 0 => pure (some ByteArray.empty)
  | n + 1 =>
      fillCore
        (read := fun ask => r.stream.read r.carrier ask)
        (takeUnread := fun count => pinnedTakeUnread r count)
        (putBack := fun chunk => pinnedBase (r.unread.set chunk))
        (n + 1) ByteArray.empty

end PinnedBufReader

namespace Shared

/-- Lift a runtime computation into a shared computation. A constructor, not an eliminator — no operation
returns the computation behind a `Shared` token.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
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

Each body runs through `Conn.serveBody`, so the connection is closed when the body is done with it.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def serveNJoin (hooks : Hooks) (l : Listener) (n : Nat) (body : Conn → Task.EAsync IO.Error Unit) :
    Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let client ← Listener.accept l hooks
    let h ← Task.MonadAsync.spawn (Conn.serveBody body client)
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

/-- One parked drain waiter: the waiting context, the continuation the delivery claim runs exactly once, and
the cancellation observer registration that retires it if the token is set while it is parked. -/
private structure DrainWaiter where
  /-- The waiting step's context. -/
  ctx   : Task.Ctx
  /-- The continuation, run by the delivery claim (the offered item, or the wait entry consuming an owed
  delivery) and never by the cancellation side. -/
  run   : Unit → Task.Ctx → IO Unit
  /-- The `Leaf.watchCancel` registration that must be removed on the normal release. -/
  watch : Nat

/-- **The one-shot state of a drain's parked waiter**, shared by the queued release item and the cancellation
observer. Exactly one transition out of `waiting` can win, so a cancellation that wins can never be followed by
the user continuation, and a delivery that wins runs it exactly once; neither decision rests on a token read
outside this lock. -/
private inductive DrainPhase where
  /-- No delivery or cancellation claim yet; this is the only state a claim may leave. -/
  | waiting
  /-- A release claimed delivery: the continuation runs exactly once, or the later `wait` entry consumes it. -/
  | delivering
  /-- The cancellation observer claimed retirement; the continuation must never run. -/
  | abandoned
  /-- The session and its waiter are retired; no later transition is possible. -/
  | retired

/-- What a wait entry's phase read decided, so no path can fall through without accounting for an owed delivery.
-/
private inductive WaitOutcome where
  /-- A release claimed delivery before this entry; run the stored continuation now, exactly once. -/
  | consume
  /-- No claim yet: the continuation was registered and the step may park. -/
  | parked
  /-- This entry claimed `retired` in the same section and must run the committed cleanup, with no continuation.
  -/
  | retireCommitted
  /-- A cancellation claim or an existing retirement owns the outcome; run no continuation. -/
  | closed

/-- The drain's one-shot promise: sealed once by the accept loop, and one phase for the single waiter. -/
private structure DrainPromise where
  /-- Whether the accept loop committed to stopping, which is what makes `children` final. No release may happen
  before this: an interval sleep lets an early child settle while later children are still to be admitted. -/
  sealed  : Bool := false
  /-- The one-shot waiter claim, taken under this same lock by `release` or the cancellation observer. -/
  phase   : DrainPhase := .waiting
  /-- The serving program's continuation, offered to the owner poll once a release claimed delivery. -/
  waiters : List DrainWaiter := []

/-- **The terminal observation a stop drain owns.**

A drain does not await the accepted children through a generic join. Its owner task awaits this private
promise, and every prompt it receives only makes the owner re-read the children's actual terminal cells:
`children` is the membership the close's cancellation snapshot and every recheck read, and `promise` holds the
serving program's continuation until the membership is sealed and the last child's cell is settled — never
until a cancellation request merely returned. -/
private structure StopDrain where
  /-- The owner poll session key this drain retires, once. -/
  session  : Nat
  /-- The one-shot waiter phase shared by the release item and the cancellation observer. -/
  promise  : Std.Mutex DrainPromise
  /-- The accepted children whose actual terminal cells the drain re-reads. -/
  children : Std.Mutex (List (Task.Task (Except IO.Error Unit)))
  /-- The stop branch's deadline disarmer, once it armed one. The cancellation cleanup runs it so a cancelled
  serving task leaves no timer behind; the normal continuation runs it too, which is idempotent. -/
  disarm   : Std.Mutex (Option (IO Unit))

/-- **End one owner poll session, firing the items the executor drained out of the sink.** The executor removes
only this session's entries and applies the close in one section; the returned batch is retained here, and each
item is fired exactly once on the owner step, where its own re-check gates it (no prompt releases a waiter on its
own). A failure while firing one item is collected and the remaining items are still fired, then the first
failure is rethrown, so a throw cannot discard the rest of the batch. -/
private def finishOwnerPollIO (e : Executor cap) (session : Nat) : IO Unit := do
  let drained ← (Sched.Executor.endOwnerPoll e session : BaseIO (List Task.Item))
  let mut failure := (none : Option IO.Error)
  for it in drained do
    try it.fire catch err => if failure.isNone then failure := some err
  match failure with
  | some err => throw err
  | none     => pure ()

/-- The step spelling of `finishOwnerPollIO`, for the serving routes. A key already retired by the cancellation
cleanup answers nothing to drain, so the second close of one session changes no state. -/
private def closeOwnerPollSession (e : Executor cap) (session : Nat) : Task.EAsync IO.Error Unit :=
  monadLift (finishOwnerPollIO e session)

/-- Record the stop branch's deadline disarmer once it armed the timer. -/
private def StopDrain.setDisarm (d : StopDrain) (a : IO Unit) : IO Unit :=
  d.disarm.atomically do set (some a)

/-- **Run one committed retirement**: take the armed deadline's disarmer once and close the session once. Only
the path that moved the phase to `retired` under the promise lock calls this, so the cancellation side never
runs the serving continuation and never retires a session whose delivery is still owed. -/
private def StopDrain.retireCommitted (d : StopDrain) (e : Executor cap) : IO Unit := do
  let armed ← d.disarm.atomically do
    let a? ← get
    set (none : Option (IO Unit))
    return a?
  match armed with
  | some a => a
  | none   => pure ()
  finishOwnerPollIO e d.session

/-- **Retire a `waiting` or `abandoned` phase exactly once.** A `delivering` phase is never retired here: its
continuation is already owed and the wait entry consumes it, so a cancellation that arrives after the release
claim cannot drop it. A second call finds `retired` (or a delivery it must not touch) and does nothing. -/
private def StopDrain.retire (d : StopDrain) (e : Executor cap) : IO Unit := do
  let first ← d.promise.atomically do
    let p ← (get : Std.AtomicT DrainPromise IO DrainPromise)
    match p.phase with
    | .waiting | .abandoned =>
        set ({ p with phase := .retired, waiters := [] } : DrainPromise)
        return true
    | .delivering | .retired => return false
  if first then d.retireCommitted e else pure ()

/-- **Release the drain's waiter: claim delivery under the promise lock, then deliver.** The claim is the one
`waiting → delivering` transition, and it is taken only after the membership closed and every child cell is
settled; the cancellation observer racing it either wins (`waiting → abandoned`, no delivery) or loses. The
winner is the only path that decides, so no token read outside this lock can be interleaved with the observer's
claim. When the release had a parked waiter, the continuation is offered to the owner poll and runs exactly once;
when it had none, the phase stays `delivering` and a later `wait` entry consumes the owed delivery in its own
step. The item carries the drain's session key, so a retired key appends nothing. -/
private def StopDrain.release (d : StopDrain) (e : Executor cap) : IO Unit := do
  let ws ← d.promise.atomically do
    let p ← (get : Std.AtomicT DrainPromise IO DrainPromise)
    match p.phase with
    | .waiting =>
        if p.sealed then
          set ({ p with phase := .delivering, waiters := [] } : DrainPromise)
          return p.waiters
        else return ([] : List DrainWaiter)
    | _ => return ([] : List DrainWaiter)
  for w in ws do
    let item : Task.Item := Task.Item.ofIndexed none (fun i => do
      -- Delivery was claimed before this item was offered, so the continuation runs exactly once. The observer
      -- may still be registered only until it runs and loses the claim; removing it here keeps that tidy.
      Leaf.unwatchCancel w.ctx.cancel w.watch
      w.run () (w.ctx.rebind i))
    let _ ← Sched.Executor.offerOwnerItem e d.session item
    pure ()

/-- **Close the drain's membership.** Called when the accept loop has committed to stopping: no child will be
added behind the scan that follows, so a release from here covers the whole membership. -/
private def StopDrain.seal (d : StopDrain) : IO Unit :=
  d.promise.atomically do
    let p ← (get : Std.AtomicT DrainPromise IO DrainPromise)
    set ({ p with sealed := true } : DrainPromise)

/-- **Re-read every child's actual terminal cell, and release the drain only when all are settled.** This runs
only as an item the owner loop fired, and `release` itself refuses until the membership is sealed and no other
claim has won. A losing cancellation's prompt that arrives before the winning claim writes its cell therefore
finds that child still pending and releases nothing; the winner's own prompt — which runs after its cell is
settled — is the one that releases. A prompt fired after its session retired can only re-scan and reach a
`release` whose keyed offer appends nothing, so it delivers no continuation. -/
private def StopDrain.recheck (d : StopDrain) (e : Executor cap) : IO Unit := do
  let hs ← d.children.atomically do return (← get)
  let mut allSettled := true
  for h in hs do
    if allSettled then
      match ← h.cell.value? with
      | some _ => pure ()
      | none   => allSettled := false
  if allSettled then d.release e

/-- **The drain's await step under the one-shot waiter phase, with the parked waiter's cancellation observer.**

The observer is registered before the promise is read, so it is active from the moment the step can park. The
phase read under the promise lock is the only arbitration, and every phase has exactly one outcome:

* `waiting` with an observer registration — the continuation is registered and the step parks; a later release
  claims `delivering`, while the cancellation observer claims `abandoned` from the same state, exactly one
  winning. A token already set while the observer runs is handled by that observer, not by a lock-holding token
  read;
* `waiting` with no registration (`Leaf.watchCancel` answered `none`, so cancellation was already observed) — this
  entry itself claims `retired` in the same section and runs the committed cleanup; no continuation is
  registered;
* `delivering` — a release claimed before this entry, with no waiter to hand an item to: this entry consumes the
  owed delivery and runs `k` exactly once, even if the token is now set, because the delivery claim precedes the
  cancellation; the observer cannot win (it claims only `waiting`) and is removed first;
* `abandoned` / `retired` — the cancellation side won (or the session retired): the observer is removed and `k`
  is not run.

This holds whether `Leaf.watchCancel` returned a registration or `none` (the observer already ran): the phase read is
what decides, so a delivering phase is never dropped by an early retirement or an empty `none` branch. The
observer transitions `waiting → abandoned`, clears the parked waiters, and offers one unstamped retire item under
the drain's key; the owner's take retires `abandoned → retired`, disarms once and closes the session once. -/
private def StopDrain.wait (d : StopDrain) (e : Executor cap) : Task.Async Unit :=
  ⟨fun k ctx => do
    let observer : IO Unit := do
      let claimed ← d.promise.atomically do
        let p ← (get : Std.AtomicT DrainPromise IO DrainPromise)
        match p.phase with
        | .waiting =>
            set ({ p with phase := .abandoned, waiters := [] } : DrainPromise)
            return true
        | _ => return false
      if claimed then
        let _ ← Sched.Executor.offerOwnerItem e d.session (Task.Item.ofAction (d.retire e))
        pure ()
    let registration? ← Leaf.watchCancel ctx.cancel observer
    let outcome ← d.promise.atomically do
      let p ← (get : Std.AtomicT DrainPromise IO DrainPromise)
      match p.phase with
      | .delivering => return WaitOutcome.consume
      | .abandoned => return WaitOutcome.closed
      | .retired => return WaitOutcome.closed
      | .waiting =>
          match registration? with
          | some registration =>
              set ({ p with waiters :=
                (⟨ctx, k, registration⟩ : DrainWaiter) :: p.waiters } : DrainPromise)
              return WaitOutcome.parked
          | none =>
              -- No observer and no cancellation is not a state this entry can park in; retire rather than
              -- leave a phase that nobody can consume.
              set ({ p with phase := .retired, waiters := [] } : DrainPromise)
              return WaitOutcome.retireCommitted
    match outcome with
    | .parked => pure ()
    | .closed =>
        match registration? with
        | some registration => Leaf.unwatchCancel ctx.cancel registration
        | none => pure ()
    | .consume =>
        match registration? with
        | some registration => Leaf.unwatchCancel ctx.cancel registration
        | none => pure ()
        k () ctx
    | .retireCommitted =>
        match registration? with
        | some registration => Leaf.unwatchCancel ctx.cancel registration
        | none => pure ()
        d.retireCommitted e⟩

/-- **Signal one child completion into the owner poll.** Under the promise lock, a `waiting` phase offers
exactly one keyed item whose action re-checks every child cell; `delivering`, `abandoned` and `retired` need no
prompt, so they enqueue nothing. This is the callback's only act: it never runs the re-check on the resolver's
thread (an already-settled cell invokes `Join.onReady` inline), so the observation always executes on the owner
lane that fires the offered item. It is `BaseIO` so the cancellation push can call it directly, which is what
keeps a cancelled child to the same single item instead of delivering a waiter item that would enqueue a second.
-/
private def StopDrain.signal (d : StopDrain) (e : Executor cap) : BaseIO Unit := do
  d.promise.atomically do
    let p ← (get : Std.AtomicT DrainPromise BaseIO DrainPromise)
    match p.phase with
    | .waiting =>
        let _ ← Sched.Executor.offerOwnerItem e d.session (Task.Item.ofAction (d.recheck e))
        pure ()
    | _ => pure ()

/-- **Add one accepted child to the drain.** The `Join` waiter registered here atomically signals the completion
through `StopDrain.signal`, which enqueues exactly one keyed owner-poll item whose action re-checks the cells.

The callback itself runs wherever the cell settles — inline on the resolver's thread for an already-settled cell,
or delivered through the resolver's push — so it must not run the re-check; the offered item is what moves that
work to the owner lane. An early settled cell may signal before the membership is sealed; `recheck`/`release`
refuse until `seal`, and the seal's own inline re-check covers that membership. The cancellation route in
`beginStop` calls the same signal directly as the cell's push, so a cancelled child produces the one item here
and not a waiter item plus a second signal item. -/
private def StopDrain.add (d : StopDrain) (e : Executor cap)
    (h : Task.Task (Except IO.Error Unit)) : IO Unit := do
  let sealed ← d.promise.atomically do
    return (← (get : Std.AtomicT DrainPromise IO DrainPromise)).sealed
  if sealed then
    throw (IO.userError
      "Runtime.serveUntilStopped: a drain child was added after the membership closed")
  d.children.atomically do set (h :: (← get))
  let ctx := Task.Ctx.unbound (← Task.Cancel.new) (fun _ => d.signal e)
  Task.Join.onReady h.cell ctx (fun _ _ => liftM (d.signal e))

/-- A drain over the accepted handles a serving route already held. -/
private def StopDrain.new (e : Executor cap) (session : Nat)
    (hs : List (Task.Task (Except IO.Error Unit))) : IO StopDrain := do
  let promise ← Std.Mutex.new ({} : DrainPromise)
  let children ← Std.Mutex.new ([] : List (Task.Task (Except IO.Error Unit)))
  let disarm ← Std.Mutex.new (none : Option (IO Unit))
  let d : StopDrain := { session, promise, children, disarm }
  for h in hs do d.add e h
  return d

/-- The accept-until-stop loop of `serveUntilStopped` and `serveUntilStoppedWithClock`: one attempt per
iteration, with the accepted connection's handle added to the drain's own membership, until
`Executor.isStopping` — then the drain awaits its private promise, which the owner poll releases only after the
membership is sealed and every child's actual terminal cell is settled, so the stop is a drain *operation*
rather than a `List.forM` in the loop. Every interval sleep is awaited on the caller's `clock`: the live one from `serveUntilStopped`, the
supplied one from the `WithClock` entries. -/
private partial def serveUntilStoppedLoop (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (clock : Clock) (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (beginStop : StopDrain → IO (IO Unit))
    (drain : StopDrain) : Task.EAsync IO.Error Unit := do
  if ← monadLift (e.isStopping : IO Bool) then
    -- The membership is final now. The re-check before parking covers an empty membership and one whose
    -- children already settled during an interval sleep; the release item is the only path that resumes this
    -- step afterwards, and a child that settles later offers its own prompt.
    monadLift (drain.seal)
    let disarm ← monadLift (beginStop drain)
    monadLift (drain.setDisarm disarm)
    monadLift (drain.recheck e)
    let _ ← Task.EAsync.ofAsync (drain.wait e)
    monadLift disarm
  else
    match ← monadLift (Listener.tryAccept l : IO (Option Conn)) with
    | some client =>
      -- The root goes through the caller-lane spawn so a closed admission is a typed IO refusal before any
      -- handle exists. `Async.spawn` would push through the refusal-blind local route and start the body
      -- anyway; the refused connection would then leak with no refusal to clean it up on. The launch carries
      -- this drain's session key: when worker `0`'s lane refuses the body's own completion during the drain,
      -- that item is offered to the session's sink, so the terminal the drain is waiting on is never dropped.
      let spawned : Except IO.Error (Task.Task (Except IO.Error Unit)) ←
        monadLift (show IO (Except IO.Error (Task.Task (Except IO.Error Unit))) from
          try
            pure (.ok (← Spawn.spawnCallerLaneOn e (some drain.session) (Conn.serveBody body client)))
          catch spawnError => pure (.error spawnError))
      match spawned with
      | .ok h =>
          monadLift (drain.add e h)
          serveUntilStoppedLoop hooks e l clock interval body beginStop drain
      | .error refusal =>
          -- The admitted connection has no body: close it, stop this listener's accept side, drain the bodies
          -- already admitted through the drain's own terminal observation, and only then report the refusal.
          -- The listener is stopped before the terminal travels, so the caller never observes the failure while
          -- this route can still accept. Either cleanup failure is context after the refusal, which stays the
          -- primary failure.
          let closeFailure? : Option IO.Error ←
            monadLift (show IO (Option IO.Error) from
              try
                Io.close client
                pure none
              catch closeError => pure (some closeError))
          let abortFailure? : Option IO.Error ←
            monadLift (show IO (Option IO.Error) from
              try
                l.abortAccept
                pure none
              catch abortError => pure (some abortError))
          let terminal : IO.Error :=
            match closeFailure?, abortFailure? with
            | some closeError, some abortError =>
                .userError
                  s!"{refusal}; closing the accepted connection also failed: {closeError}; \
                     stopping the listener also failed: {abortError}"
            | some closeError, none =>
                .userError s!"{refusal}; closing the accepted connection also failed: {closeError}"
            | none, some abortError =>
                .userError s!"{refusal}; stopping the listener also failed: {abortError}"
            | none, none => refusal
          monadLift (drain.seal)
          -- The refused root is a stop: arm the caller's grace deadline exactly as the ordinary stop branch
          -- does, so the prior bodies drain under it and `Io.abortAll` still fires if they hang. The refusal
          -- stays the terminal.
          let disarm ← monadLift (beginStop drain)
          monadLift (drain.setDisarm disarm)
          monadLift (drain.recheck e)
          let _ ← Task.EAsync.ofAsync (drain.wait e)
          monadLift disarm
          throw terminal
    | none =>
      Task.EAsync.ofAsync (do
        Time.sleep clock interval)
      serveUntilStoppedLoop hooks e l clock interval body beginStop drain

/-- **`serveUntilStopped` on the caller's clock.** The same accept loop and drain, with the poll interval
awaited on `clock`; nothing on this path selects the live clock, so a driver holding a harness clock decides the
instant the next attempt runs. The production entry `serveUntilStopped` passes `Clock.live hooks` instead. The
body-await stop-safety limit stated at `serveUntilStopped` applies here unchanged: the session fallback and the
admitted-lane settlement are the two post-close deliveries that survive, and any other completion is not
stop-safe after admission closes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def serveUntilStoppedWithClock (hooks : Hooks) (clock : Clock) (e : Sched.Executor Task.Item cap)
    (l : Listener) (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  -- The session opens before the accept loop can park: an accepted body's prompt and a post-stop outcome both
  -- need an owner that will still be polling, and the close is what lets a stop drain leave.
  let session ← monadLift (Sched.Executor.beginOwnerPoll e)
  let drain ← monadLift (StopDrain.new e session hs)
  let noDeadline : StopDrain → IO (IO Unit) := fun _ => pure (pure ())
  let _ ←
    try
      serveUntilStoppedLoop hooks e l clock interval body noDeadline drain
    catch err =>
      closeOwnerPollSession e session
      throw err
  closeOwnerPollSession e session

/-- **Accept until the executor is stopping, then await joined drain members and return.**

The route stops accepting and awaits each body that has joined the drain membership until it reaches terminal.
A listener-accepted connection whose body has not joined that membership is outside this guarantee; no order or
completion promise is made for it. It takes the executor because the decision it makes is the executor's own
flag; `Executor.isStopping` is the reading, and there is no second copy of it here. The outstanding handles are the
drain's own membership, and the stop awaits that drain's private promise: every offered prompt makes the owner
re-read each child's actual terminal cell, and the promise is released only when all of them are settled. A
cancellation request returning is never the release condition — a losing claim's `after` may run before the
winning claim writes its cell.

The trailing `hs` parameter is the loop's initial membership, kept so the signature is unchanged; callers pass
`[]`, and `StopDrain.new` adds each handle's terminal observation once, at entry, before the loop runs.

**What stops being admitted, and what keeps draining.** The guarantee above is about *observing the cell* of each
body that has joined the drain membership: a member that reaches terminal after admission closes is still awaited
and its error reported. A stop closes admission to work that has not started, not to a chain already running, so
two kinds of delivery still land while the drain runs, and each has its own rule.

The **session fallback** is the serving route's, and it does not check the producer's lane. A body launched with
this session's key produces its root completion at worker `0`'s lane; when that lane refuses the push,
`callerRootPush` offers the item to the session's owner-poll sink instead of dropping it, and the owner drain
fires it. What admits it is a live session the route opened before the body could park — not who the producer is.

The **admitted-lane** rule is the executor's, and it is what an awaited operation relies on: when a registration
or a commit arrives from a step still running on one of this executor's lanes, it is retained or accepted after
the close (the admitted-lane check), and the completion — delivered by the loop the driver is still pumping —
retires that registration and settles the waiter on the owner's lane.

Every other post-close delivery is **refused**, with nothing appended and no terminal invented. That covers a
completion that reaches the executor from a thread on none of its lanes, a commit whose registration the close
already took (the stop section's closed settlement is the one that reaches the cell), and a chain no serving
session launched. A body await that has to survive that has to settle through an owner-settled/value-slot route
— the `OwnerStop` capability, the typed admission sidecar, or a private owner-published slot — rather than
through generic `Join`. Generic `Join` itself is unchanged.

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
the next attempt runs.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def serveUntilStopped (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit :=
  serveUntilStoppedWithClock hooks (Clock.live hooks) e l interval body hs

/-- **`serveUntilStoppedWithDeadline` on the caller's clock.** Both runtime-managed instants are `clock`: each
poll interval is awaited on it, and the grace timer is armed with `clock.schedule`. Nothing on this path selects
the live clock, so a driver holding a harness clock decides when the next attempt runs and when the drain
deadline expires. The production entry passes `Clock.live hooks` instead. The body-await stop-safety limit
stated at `serveUntilStopped` applies unchanged: the session fallback and the admitted-lane settlement are the
two post-close deliveries that survive, any other completion is not stop-safe, and the grace deadline cancels and
aborts — it does not turn such a refused delivery into a terminal.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def serveUntilStoppedWithDeadlineWithClock (hooks : Hooks) (clock : Clock)
    (e : Sched.Executor Task.Item cap) (l : Listener)
    (interval : Std.Time.Millisecond.Offset) (grace : Std.Time.Millisecond.Offset)
    (body : Conn → Task.EAsync IO.Error Unit)
    (hs : List (Task.Task (Except IO.Error Unit))) : Task.EAsync IO.Error Unit := do
  -- The session opens before the accept loop can park, so the deadline's prompt and the drain's own release
  -- both find an owner that is still polling; the close below is what lets a stop drain leave.
  let session ← monadLift (Sched.Executor.beginOwnerPoll e)
  let drain ← monadLift (StopDrain.new e session hs)
  let beginStop (drain : StopDrain) : IO (IO Unit) := do
    -- Capture the membership here: the grace callback runs while the drain is already awaiting its promise,
    -- and this snapshot is the set the deadline cancels.
    let inFlight ← drain.children.atomically (do return (← get))
    let cancel ← Task.Cancel.new
    let atDeadline : IO Unit := do
      -- The deadline cancels each accepted child through the drain's own route: the cell's push is the
      -- `waiting`-gated signal itself, so the settle enqueues the one keyed owner-poll item whose action
      -- re-checks the cells on the owner lane. That item is the same single observation the child's `Join`
      -- waiter would have produced; passing the signal as the push avoids delivering a waiter item that would
      -- then enqueue a second item for the same completion. `Task.cancelCore`'s `after` enqueues nothing.
      let mut failure := (none : Option IO.Error)
      for h in inFlight do
        try
          let after : IO Unit := pure ()
          LeanIn.Task.Task.cancelCore h (fun _ => drain.signal e)
            (.error (.userError "the drain deadline expired")) after
        catch e =>
          if failure.isNone then failure := some e
      Io.abortAll
      match failure with
      | some e => throw e
      | none   => pure ()
    clock.schedule grace cancel atDeadline
    return (Task.Cancel.set cancel : IO Unit)
  let _ ←
    try
      serveUntilStoppedLoop hooks e l clock interval body beginStop drain
    catch err =>
      closeOwnerPollSession e session
      throw err
  closeOwnerPollSession e session

/-- **`serveUntilStopped` with a grace deadline.** Once the executor is stopping, the loop arms a
one-shot timer for `grace`: if the drain members have not all settled by then, `Io.stop`
retires the loop, which fails parked operations and aborts parked timers, so a handler that would sleep
forever cannot hold shutdown. The timer is disarmed when the drain returns first, so a completed drain
is not followed by an unrelated loop stop.

Both instants this entry manages are one clock: `serveUntilStoppedWithDeadline` uses `Clock.live hooks` for the
poll interval and the grace timer, and `serveUntilStoppedWithDeadlineWithClock` uses the caller's clock for both.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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
connection is closed when the body is done with it.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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
in the waiter's own step, so the loop can never be handed a permit it then skips.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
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
local completion would strand it there.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def spawnShared (e : Executor cap) (a : Task.Async α) : IO (Task.Task α) := do
  let cell ← Task.Join.new
  let cancel ← Task.Cancel.new
  let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel e a (fun v ctx => Task.settleCompleted ⟨cell, cancel⟩ ctx.resumeShared v))
  match ← Sched.Executor.tryPushInjectRaw e (Task.Item.sendable it).val with
  | .accepted =>
      match e.taskLifecycle? with
      | some lc => lc.noteSpawn
      | none => pure ()
  | .refused => throw Sched.Executor.closedSharedError
  return ⟨cell, cancel⟩

/-- **Wait for the program a route drives on carriers it already started, then release them.** The caller does
not park on the carriers' condition variable: it awaits its own completion cell and the carriers' exit cell, so
a `notifyOne` meant for a worker cannot be taken by the caller. The wait also observes the carriers themselves
(`Carriers.anyFinished` and `Executor.carrierExited`), so a carrier that ends before the program completes — an
exception escaping its shift, including a pre-shift failure — releases the wait instead of leaving the caller
waiting for a completion that cannot arrive. The carriers are stopped and joined on every exit, and a worker's
own failure is raised by the join rather than reported as a clean run; a carrier that left without a result
surfaces as the existing no-result error. -/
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
      e.notifyCarrierWaiters
      e.noteFinished
      if let some e := failure then throw e
    let it := Task.Item.ofIndexed (some cancel) (fired cancel e a finish)
    e.pushInjectIO (Task.Item.sendable it)
    -- **Stop waiting when the program finishes, or when a carrier leaves.** Waiting only on the program's own
    -- cell would wait forever if a carrier raised: the exception ends that thread and nothing then delivers the
    -- completion. The wait is on the executor's carrier-exit condition with `done` as its ready predicate, not on
    -- `e.cv`, because a push wakes one waiter and the caller competing for that wake would leave a carrier asleep.
    let mut waiting := true
    while waiting do
      let finished ← done.atomically do return (← get).isSome
      if finished then waiting := false
      else
        let anyFinished ← c.anyFinished
        if anyFinished then waiting := false
        else if ← e.carrierExited then waiting := false
        else
          e.waitCarrierExitOrReady
            (ready := do return (← done.atomically do return (← get)).isSome)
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
variable: it awaits the program's completion cell and the carriers' exit cell, so a `notifyOne` meant for a
worker cannot be taken by the caller. The wait also observes the carriers themselves (`Carriers.anyFinished` and
`Executor.carrierExited`), so a carrier that ends before the program completes — an exception escaping its
shift — ends the wait instead of leaving the caller waiting for a completion that cannot arrive. The carriers are stopped and joined on every exit after they start, and a worker's
own failure is raised by the join rather than reported as a clean run; a carrier that left without a result
surfaces as the existing no-result error. **Entry-form classification:** plain-run-safe — each of the `p` carriers owns and registers its own carrier loop, and the calling thread itself owns no loop; see `docs/interface.md` §8.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runCarriersWait (e : Executor cap) (p : Nat) (a : Task.Async α) : IO (Carriers cap × α) := do
  if p == 0 then throw (.userError "Runtime.runCarriersWait: at least one carrier is required")
  let c ← startCarriersFrom e 0 p
  let v ← waitCarriers e c a
  return (c, v)

/-- **The owner-origin-aware pinned delivery verb for a worker's connection route.**

Outside a carrier-loop teardown, a delivery from the worker's registered driver keeps the owner-only lane
append (`pushPinnedOwnerRaw`: no readiness bit and no wake, admitted even after `Executor.stop` publishes
`stopping` so the owner lane's own drain serves it). Any other calling thread uses `ownerLanePush`'s
admission-reporting foreign push instead of the fatal foreign-maker verb, so an off-lane owner-path call is
refused by admission and leaves nothing behind rather than terminating the process.

During any carrier-loop teardown (`inCarrierTeardown`, process-wide), outstanding native raw/direct callbacks
are drained on the teardown thread after its lane's take loop has ended, so an owner-only push would either be
refused as foreign or append behind a drain that has already passed. That path performs no owner-only push and
no inline firing: it tries the admission-reporting foreign push (`tryPushPinnedRaw`), and an accepted item
lands on the lane with its readiness and wake for a live executor's later drain. When admission is refused (the
executor stopped or the lane's admission closed), this is a sound refused-teardown drop: the stop section
already owns the pending operation's settlement, and the late drained completion is inert under the
operation's first-wins guard. It appends nothing behind a passed drain and raises nothing. -/
private def pinnedOwnerPush (e : Executor cap) (worker : Nat) : Task.Item → BaseIO Unit :=
  fun it => do
    if ← LeanIn.Runtime.inCarrierTeardown then
      match ← Sched.Executor.tryPushPinnedRaw e worker (Task.Item.sendable it).val with
      | .accepted => pure ()
      | .refused => pure ()
    else
      let _ ← LeanIn.Runtime.ownerLanePush e worker it
      pure ()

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

/-- **The internal outcome a started pinned body task publishes.** It separates the body's own value/error
result from a cancellation request, so the one settlement watcher can map both onto the public settlement
vocabulary exactly once. Private: only this file's start flow constructs or observes one. -/
private inductive PinnedEntryBodyOutcome (α : Type) where
  /-- The body task settled normally: its `Except` value is the body result. -/
  | body (result : Except IO.Error α)
  /-- The body task was cancelled with the caller's reason. -/
  | cancelled (reason : IO.Error)

/-- **Why a public pinned-lane entry refused to start.** A pure typed refusal, so a caller branches on the
constructor rather than matching error strings: `.noIdentity` when the calling step has no current owner-lane
identity, `.wrongExecutor` when the current identity names another executor than the supplied one,
`.unregisteredThread` when the calling thread is not registered as a lane of the supplied executor, and
`.stoppedLane` when the supplied executor is stopping or refuses admission. -/
inductive PinnedEntryRefusal where
  /-- The calling step has no current owner-lane identity (for example an ownerless compiled context). -/
  | noIdentity
  /-- The calling step's current identity names a different executor than the supplied one. -/
  | wrongExecutor
  /-- The calling thread is not registered as a lane of the supplied executor. -/
  | unregisteredThread
  /-- The target executor is stopping, closed admission, or the target lane refused the start. -/
  | stoppedLane
deriving Inhabited, BEq, Repr

/-- **The one-shot settlement of a started pinned entry.** `.completed` carries the body's returned value,
`.failed` carries a body-returned failure or a raw body step throw, `.cancelled` carries an admitted
cancellation reason only after the cancellation cleanup reached terminal, and `.laneStopped` means the target
executor's stop took the entry's stop registration. -/
inductive PinnedEntrySettlement (α : Type) where
  /-- The body returned `.ok value`. -/
  | completed (value : α)
  /-- The body returned `.error cause` or a body step threw `cause`. -/
  | failed (cause : IO.Error)
  /-- An admitted cancellation settled the body with `reason` after its cleanup finished. -/
  | cancelled (reason : IO.Error)
  /-- The target executor stopped and took the entry's stop registration. -/
  | laneStopped

/-- **The answer to a pinned entry cancellation request.** `.requested` means the request was admitted to the
target owner lane, not that it settled; `.alreadyDone` means the body token or a settlement cell already had a
value; and `.stopped` means the target route was not live or the target lane refused the request. -/
inductive PinnedEntryCancel where
  /-- The cancellation request was admitted to the target owner lane. -/
  | requested
  /-- The entry was already cancelled or settled, so no request was enqueued. -/
  | alreadyDone
  /-- The target route was unavailable or refused the request. -/
  | stopped
deriving Inhabited, BEq, Repr

/-- The representation of a started pinned entry: its one-shot settlement cell, the body task handle, the
captured typed foreign admission push for its target lane, the route-live check, and the shared delivery route.
Private: no public operation projects any field. -/
private structure PinnedEntryImpl (α : Type) where
  /-- The entry's one-shot settlement cell, observed by every awaiter. -/
  entryCell : Task.Join (PinnedEntrySettlement α)
  /-- The body task handle: its cell receives the internal body outcome and its token is the body's own
  cancellation token. -/
  bodyHandle : Task.Task (PinnedEntryBodyOutcome α)
  /-- The captured typed admission push for the target owner lane, reporting whether a cancellation request was
  enqueued rather than discarded. -/
  admissionPush : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  /-- Whether the captured target route is still live, read before a cancellation request is enqueued. -/
  routeLive : IO Bool
  /-- The executor's shared delivery route, used to resolve the settlement cell and deliver its waiters. -/
  sharedPush : Task.Item → BaseIO Unit

namespace PinnedEntry

/-- The operations behind a pinned entry handle, kept in a private spec so the public type has no public
eliminator: no `casesOn` can reach the settlement cell, body handle, admission push or route behind one. -/
private structure Spec (α : Type) where
  /-- The value's own type. -/
  ty : Type
  /-- Wrap an implementation a constructor produced. -/
  ofImpl : PinnedEntryImpl α → ty
  /-- Unwrap a value for an operation inside this file. -/
  toImpl : ty → PinnedEntryImpl α

private def specImpl (α : Type) : Spec α where
  ty := PinnedEntryImpl α
  ofImpl := id
  toImpl := id

private opaque spec (α : Type) : Spec α := specImpl α

end PinnedEntry

/-- **A handle on a pinned computation started on a worker's pinned lane.** Its representation — the
settlement cell, body handle, captured target admission push, route-live check and shared delivery route — is
the private spec's, so a caller can hold one and await or cancel it, and no public operation unwraps it. It is
produced only by `Pinned.start`/`Pinned.startOn` once their lane verification and admission accept a start. -/
def PinnedEntry (α : Type) : Type := (PinnedEntry.spec α).ty

namespace PinnedEntry

/-- Build a handle from its private implementation. Private: only the start flow constructs one. -/
private def ofImpl {α : Type} (impl : PinnedEntryImpl α) : PinnedEntry α :=
  (PinnedEntry.spec α).ofImpl impl

/-- The handle's private representation, for this file's operations. -/
private def toImpl {α : Type} (h : PinnedEntry α) : PinnedEntryImpl α :=
  (PinnedEntry.spec α).toImpl h

/-- **Await this entry's one-shot settlement from any unpinned worker.** Multiple awaits observe the same
settlement; a caller-cancelled await removes only its own join waiter and does not cancel or move the body. The
unpinned caller may resume on any carrier through the shared delivery route.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def await {α : Type} (h : PinnedEntry α) : Task.Async (PinnedEntrySettlement α) :=
  ⟨fun k ctx => Task.Join.onReady (PinnedEntry.toImpl h).entryCell ctx k⟩

/-- **Await this entry's settlement inside a Shared computation.** A thin `Shared.ofAsync` wrapper over
`PinnedEntry.await`; it adds no behavior of its own and may resume on any carrier.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def awaitShared {α : Type} (h : PinnedEntry α) : Shared (PinnedEntrySettlement α) :=
  Shared.ofAsync (PinnedEntry.await h)

/-- **Request cancellation of this entry on its target owner lane.** A live route with an already-cancelled
body token or an already-settled body/entry cell answers `.alreadyDone` without enqueueing; otherwise the
request is pushed through the handle's captured typed admission push and answers `.requested` when admitted or
`.stopped` when the route is not live or admission refused. Admission is a request, not a settlement: the
target-lane item re-checks the body token and both settlement cells before calling `Task.Task.cancel`, whose
cancellation publication reaches the entry only through the single stop-registration commit. A caller that
cancels an await or drops the handle does not cancel the body; this operation is the explicit cancellation
request.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def cancel {α : Type} (h : PinnedEntry α) (reason : IO.Error) : IO PinnedEntryCancel := do
  let impl := PinnedEntry.toImpl h
  if ← impl.routeLive then
    if ← impl.bodyHandle.token.isSet then
      pure .alreadyDone
    else
      match ← impl.bodyHandle.cell.value? with
      | some _ => pure .alreadyDone
      | none =>
          match ← impl.entryCell.value? with
          | some _ => pure .alreadyDone
          | none =>
              let cancelAction : Task.Item :=
                Task.Item.ofAction (do
                  -- The request runs on the target owner lane; re-check before cancelling so a body or
                  -- settlement that won in the meantime is not perturbed and the cancellation token is set
                  -- at most once.
                  if ← impl.bodyHandle.token.isSet then
                    pure ()
                  else
                    match ← impl.bodyHandle.cell.value? with
                    | some _ => pure ()
                    | none =>
                        match ← impl.entryCell.value? with
                        | some _ => pure ()
                        | none =>
                            Task.Task.cancel impl.bodyHandle impl.sharedPush (.cancelled reason))
              match ← impl.admissionPush cancelAction with
              | .accepted => pure .requested
              | .refused => pure .stopped
  else
    pure .stopped

/-- **Request cancellation of this entry inside a Shared computation.** A thin `Shared.ofAsync` wrapper over
`PinnedEntry.cancel`; it adds no behavior of its own.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def cancelShared {α : Type} (h : PinnedEntry α) (reason : IO.Error) : Shared PinnedEntryCancel :=
  Shared.ofAsync (Task.Async.ofIO (PinnedEntry.cancel h reason))

end PinnedEntry

namespace Pinned

/-- Run one `IO` action inside the entry's typed-refusal EAsync channel. The action's own failures remain raw
step failures rather than being mapped onto a refusal constructor the vocabulary does not have. -/
private def pinnedEntryIO {α : Type} (act : IO α) :
    Task.EAsync PinnedEntryRefusal α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- Run one `BaseIO` action inside the entry's typed-refusal EAsync channel. -/
private def pinnedEntryBase {α : Type} (act : BaseIO α) :
    Task.EAsync PinnedEntryRefusal α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act : IO α))

/-- The shared start flow behind `Pinned.start` and `Pinned.startOn`. Verifies the calling step's owner-lane
identity against the supplied executor, the calling thread's lane registration, and the executor's liveness;
resolves the target worker (the caller's own lane or the normalized explicit worker); installs a stop
registration and a single settlement watcher on the body task cell; builds the body context at fire time from
the executor's real routes and identity with only the caller's ambient `Local`; and pushes the body item onto
the target pinned lane. A refused push retires the stop registration with no handle returned. -/
private def startOnCore {α : Type} (e : Executor cap) (requestedWorker? : Option Nat)
    (body : Pinned α) : Task.EAsync PinnedEntryRefusal (PinnedEntry α) := do
  let callerLocal ← Task.EAsync.ofAsync Task.Async.«local»
  let lane? ← Task.EAsync.ofAsync stepOwnerLane?
  let token := Sched.Executor.ownerToken e
  let callerWorker ←
    match lane? with
    | none => throw .noIdentity
    | some (laneToken, laneWorker) =>
        if Sched.Executor.OwnerToken.same laneToken token then pure laneWorker
        else throw .wrongExecutor
  let capCaller := e.ownerStop (e.workerId callerWorker)
  match ← pinnedEntryBase (Sched.Executor.OwnerStop.firesOnRegisteredLane? capCaller) with
  | some true => pure ()
  | _ => throw .unregisteredThread
  let target :=
    match requestedWorker? with
    | some worker => (e.workerId worker).index
    | none => callerWorker
  let capTarget := e.ownerStop (e.workerId target)
  if ← pinnedEntryIO e.isStopping then
    throw .stoppedLane
  else
    pure ()
  let entryCell ← pinnedEntryIO (Task.Join.new : IO (Task.Join (PinnedEntrySettlement α)))
  let bodyCell ← pinnedEntryIO
    (Task.Join.new : IO (Task.Join (PinnedEntryBodyOutcome α)))
  let bodyRef ← pinnedEntryIO
    (IO.mkRef (none : Option (Task.Task (PinnedEntryBodyOutcome α))))
  let onRawThrow : IO.Error → IO Unit := fun err => do
    match ← bodyRef.get with
    | some h => Task.settleCompleted h (sharedPush e) (.body (.error err))
    | none => pure ()
  let bodyToken ← pinnedEntryIO (Task.Cancel.freshCleanup onRawThrow)
  let bodyToken := Task.Cancel.withLifecycle bodyToken e.taskLifecycle?
  let bodyHandle : Task.Task (PinnedEntryBodyOutcome α) := ⟨bodyCell, bodyToken⟩
  pinnedEntryIO (bodyRef.set (some bodyHandle))
  let watcherToken ← pinnedEntryIO Task.Cancel.new
  let routeLive : IO Bool := do return !(← e.isStopping)
  let env : PinnedEnv :=
    { owner := target
      executorToken := token
      lifecycle := e.taskLifecycle?
      «local» := callerLocal
      cleanupPush := pinnedForeignPush e target
      ownerPush := pinnedOwnerPush e target
      admissionPush := pinnedForeignAdmissionPush e target
      pinnedPush := pinnedForeignAdmissionPush e
      routeLive := routeLive
      ownerLaneRegistered := registeredOnOwnerLane capTarget
      closedFlag := none
      onStopItem := Sched.Executor.OwnerStop.register capTarget
      onStopItemStrict := Sched.Executor.OwnerStop.registerStrict capTarget
      commitStop := Sched.Executor.OwnerStop.commit capTarget
      commitStopOwner := Sched.Executor.OwnerStop.commitOwner capTarget
      registerCloseSlot := Sched.Executor.registerCloseSlot e (e.workerId target)
      commitCloseSlotOwner := Sched.Executor.commitCloseSlotOwner e (e.workerId target)
      cancelStop := fun id => Sched.Executor.OwnerStop.cancel capTarget id }
  let closedItem : Task.Item :=
    Task.Item.ofAction (do
      let _ ← Task.Join.resolveFirst? entryCell (sharedPush e)
        (.laneStopped : PinnedEntrySettlement α)
      pure ())
  let stopId ←
    match ← pinnedEntryBase (Sched.Executor.OwnerStop.register capTarget closedItem) with
    | some id => pure id
    | none => throw .stoppedLane
  let bodyItem : Task.Item :=
    Task.Item.ofIndexed (some bodyToken) (fun i => do
      let bodyCtx : Task.Ctx :=
        Task.Ctx.at bodyToken
          (fun n it => (e.route n).enqueue it)
          (sharedPush e)
          (fun n it => Sched.Executor.tryPushPinnedRaw e n (Task.Item.sendable it).val)
          (Sched.Executor.ownerToken e)
          callerLocal
          i
          (some fun it => Sched.Executor.tryPushInjectRaw e (Task.Item.sendable it).val)
          (some capTarget)
          (ownerIdentities e)
          (e.taskLifecycle?)
      match e.taskLifecycle? with
      | some lc => lc.noteFirstFire
      | none => pure ()
      (Pinned.run body env).step
        (fun r _ => Task.settleCompleted bodyHandle (sharedPush e) (.body r))
        bodyCtx)
  -- Exactly one settlement watcher observes the body task cell. Whichever body outcome wins, the watcher maps
  -- it onto the public settlement and commits it through the lane-rechecked owner-origin spelling on the one
  -- stop registration: a callback on the registered owner lane takes the no-wake owner push and any other
  -- thread falls back to the foreign commit's readiness, broadcast and installed wake; a refused commit means
  -- the target executor's stop section already owns the settlement and queued the closed item.
  let watcherCtx : Task.Ctx := Task.Ctx.unbound watcherToken (sharedPush e)
  pinnedEntryIO
    (Task.Join.onReady bodyCell watcherCtx fun outcome _ => do
      let settlement : PinnedEntrySettlement α :=
        match outcome with
        | .body (.ok v) => .completed v
        | .body (.error err) => .failed err
        | .cancelled reason => .cancelled reason
      let resultItem : Task.Item :=
        Task.Item.ofAction (do
          let _ ← Task.Join.resolveFirst? entryCell (sharedPush e) settlement
          pure ())
      match ← env.commitStopOwner stopId resultItem with
      | .accepted => pure ()
      | .refused => pure ())
  match ← pinnedEntryBase (e.tryPushPinnedRaw target (Task.Item.sendable bodyItem).val) with
  | .refused =>
      pinnedEntryIO (capTarget.cancel stopId)
      throw .stoppedLane
  | .accepted =>
      (match e.taskLifecycle? with
       | some lc => do
           let _ ← pinnedEntryIO lc.noteSpawn
           pure ()
       | none => pure ())
      pure (PinnedEntry.ofImpl
        { entryCell := entryCell
          bodyHandle := bodyHandle
          admissionPush := pinnedForeignAdmissionPush e target
          routeLive := routeLive
          sharedPush := sharedPush e })

/-- **Start a pinned computation on the current firing worker's pinned lane of `e`.** The calling step must
carry a current owner-lane identity naming `e`'s executor (absent identity and another executor's lane refuse
as `.noIdentity` and `.wrongExecutor`), the calling thread must be registered as that executor's lane
(`.unregisteredThread` otherwise), and `e` must not be stopping (`.stoppedLane`). The body runs under an
owner-lane `PinnedEnv` whose context is built at fire time from `e`'s real routes and identity, carrying only
the caller's ambient `Local`; the body keeps its owner lane and its `Pinned` operations work normally. A refused
start enqueues no body and returns no handle. No connection or dial is performed. The returned handle can be
awaited from any unpinned worker and cancelled only through its explicit cancellation request.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def start {α : Type} (e : Executor cap) (body : Pinned α) :
    Task.EAsync PinnedEntryRefusal (PinnedEntry α) :=
  startOnCore e none body

/-- **Start a pinned computation on an explicitly selected worker's pinned lane of `e`.** Worker verification
and liveness checks are those of `Pinned.start`; the explicit worker index is normalized by the executor's
carrier count (`Executor.workerId`), so an out-of-range index aliases the lane it resolves to. The body runs
under that target worker's owner-lane `PinnedEnv` and its context is built at fire time from `e`'s real routes
and identity, carrying only the caller's ambient `Local`. A refused start enqueues no body and returns no
handle; no connection or dial is performed.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def startOn {α : Type} (e : Executor cap) (worker : Nat) (body : Pinned α) :
    Task.EAsync PinnedEntryRefusal (PinnedEntry α) :=
  startOnCore e (some worker) body

/-- **Start a pinned computation on the current worker's pinned lane inside a Shared computation.** A thin
`Shared.ofAsync` wrapper over `Pinned.start`; its result keeps the four typed refusals as the returned
`Except` error arm and adds no behavior of its own. No connection is opened.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def startShared {α : Type} (e : Executor cap) (body : Pinned α) :
    Shared (Except PinnedEntryRefusal (PinnedEntry α)) :=
  Shared.ofAsync (Pinned.start e body)

/-- **Start a pinned computation on the explicitly selected worker's pinned lane inside a Shared
computation.** A thin `Shared.ofAsync` wrapper over `Pinned.startOn`; its result keeps the four typed refusals
as the returned `Except` error arm and adds no behavior of its own. No connection is opened.
**Awaitability:** shared — Shared monad; not machine-awaitable (no Awaitable instance). -/
def startOnShared {α : Type} (e : Executor cap) (worker : Nat) (body : Pinned α) :
    Shared (Except PinnedEntryRefusal (PinnedEntry α)) :=
  Shared.ofAsync (Pinned.startOn e worker body)

end Pinned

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
    monadLift (PinnedConn.markClosed pc)
    match failed? with
    | none   => pure ()
    | some e => throw e


/-- One pinned installation's verified carrier worker, connection token and runtime environment. -/
private structure PinnedInstallation where
  worker : Nat
  pc : PinnedConn
  env : PinnedEnv

/-- **Install the owning carrier's pinned delivery route on an already-accepted connection.** This is the core
behind `Conn.servePinned` and the caller-owned pinned serve route: it performs every ownership and registration
guard, publishes the worker's pinned delivery route, and builds the connection token and runtime environment the
body will run with. The owning carrier is the accepting one for
a connection that has not been moved and the target loop after `Conn.rehome`.

The owner is taken from the runtime, never from caller-supplied worker metadata. The caller's opaque firing
identity must name the executor it was given, and the runtime's own registration for the calling thread must
agree that it runs that executor's lane (so a synthetic or unbound context cannot borrow an identity). A
connection constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end) is refused before
anything is installed, and the ownership proof is the connection's current loop id — the calling thread must be
the thread that `Conn.acceptedLoopId?` names: the accepting thread before a move, the target thread after one.
An absent identity, another executor's lane at the same worker index, another worker's thread, a connection
constructed on a pinned owner route, and a connection whose delivery route is already installed are each refused
before the body or any socket work. A refused installation runs no delivery and leaves the connection untouched.

The installed route is the one the group route installs: the owning worker's owner-only and foreign pinned
verbs, the foreign admission verb, and the owner's stop capability, so a foreign completion and the close settle
on that carrier. It returns the verified installation for the caller's body route. -/
private def pinnedInstallAccepted (e : Executor cap) (c : Conn) :
    Task.EAsync IO.Error PinnedInstallation := do
  let callerLocal ← Task.EAsync.ofAsync Task.Async.«local»
  -- A connection constructed on a pinned owner route is not this wrapper's to take, and refusing it here
  -- installs nothing: the group route and a pinned connect own its owner placement. This is the first guard,
  -- so a direct group-accepted connection is refused before any owner check or route installation.
  if ← monadLift (Conn.pinsOwner? c) then
    throw (.userError servePinnedPinnedRouteMessage)
  -- The caller's lane must name the supplied executor; an equal worker index of another executor is not
  -- ownership.
  let lane? ← Task.EAsync.ofAsync stepOwnerLane?
  let token := Sched.Executor.ownerToken e
  let worker ←
    match lane? with
    | none =>
        throw (.userError servePinnedNoIdentityMessage)
    | some (laneToken, laneWorker) =>
        if Sched.Executor.OwnerToken.same laneToken token then pure laneWorker
        else throw (.userError servePinnedWrongExecutorMessage)
  let cap := e.ownerStop (e.workerId worker)
  -- The runtime's registration for the calling thread is the only thread fact the lane check consults: a
  -- context that claims this executor's lane but is not running on it is refused.
  match ← monadLift (Sched.Executor.OwnerStop.firesOnRegisteredLane? cap) with
  | some true => pure ()
  | _ =>
      throw (.userError servePinnedNotRegisteredMessage)
  -- The ownership proof is the connection's own current loop id: the calling thread must be the thread the
  -- connection names — the accepting thread before a move, the target thread after one. The caller-lane route
  -- keeps the accept chain on that thread, so a general shared-root accept that resumes elsewhere is refused
  -- here rather than moved.
  let here ← monadLift (show BaseIO Nat from do return (← IO.getTID).toNat)
  let accepted? ← monadLift (Conn.acceptedLoopId? c)
  match accepted? with
  | none =>
      throw (.userError servePinnedNotAcceptedMessage)
  | some acceptingThread =>
      unless acceptingThread == here do
        throw (.userError (servePinnedOwnerThreadMessage acceptingThread here))
  let routeLive : IO Bool := do return !(← e.isStopping)
  -- The route cell publishes exactly once, so a refusal here is the observation that this connection was
  -- already served (by an earlier `Conn.servePinned` or by `Conn.serveBody`); it happens before the body
  -- starts and before any socket submission. `Conn.setDelivery` reports its refusal by raising an `IO`
  -- exception, so the catch has to sit inside the lifted action: a `try` over the lifted computation sees
  -- only the `Except` channel and would let the exception escape into the carrier thread instead of producing
  -- the wrapper's typed refusal.
  let published ← monadLift (show IO (Except IO.Error Unit) from
    try
      pure (.ok (← Conn.setDelivery c (pinnedOwnerPush e worker) (pinnedForeignPush e worker)
        (some (pinnedForeignAdmissionPush e worker))
        (some fun item => do
          match ← Sched.Executor.OwnerStop.register cap item with
          | some _ => return .accepted
          | none   => return .refused)
        (some cap)))
    catch err => pure (.error err))
  match published with
  | .error err =>
      throw (.userError (servePinnedAlreadyServedMessage (toString err)))
  | .ok () => pure ()
  let pc ← monadLift (PinnedConn.ofConn c worker token
    (pinnedForeignPush e worker) (pinnedOwnerPush e worker) (pinnedForeignAdmissionPush e worker)
    (pinnedForeignAdmissionPush e) routeLive
    (registeredOnOwnerLane cap)
    (Sched.Executor.OwnerStop.register cap)
    (Sched.Executor.OwnerStop.registerStrict cap)
    (Sched.Executor.OwnerStop.commit cap)
    (Sched.Executor.OwnerStop.commitOwner cap)
    (Sched.Executor.registerCloseSlot e (e.workerId worker))
    (Sched.Executor.commitCloseSlotOwner e (e.workerId worker))
    (fun id => Sched.Executor.OwnerStop.cancel cap id) (e.taskLifecycle?) callerLocal)
  let env : PinnedEnv :=
    { owner := worker
      executorToken := token
      lifecycle := e.taskLifecycle?
      «local» := callerLocal
      cleanupPush := pinnedForeignPush e worker
      ownerPush := pinnedOwnerPush e worker
      admissionPush := pinnedForeignAdmissionPush e worker
      pinnedPush := pinnedForeignAdmissionPush e
      routeLive := routeLive
      ownerLaneRegistered := registeredOnOwnerLane cap
      closedFlag := some (PinnedConn.toImpl pc).closedFlag
      onStopItem := Sched.Executor.OwnerStop.register cap
      onStopItemStrict := Sched.Executor.OwnerStop.registerStrict cap
      commitStop := Sched.Executor.OwnerStop.commit cap
      commitStopOwner := Sched.Executor.OwnerStop.commitOwner cap
      registerCloseSlot := Sched.Executor.registerCloseSlot e (e.workerId worker)
      commitCloseSlotOwner := Sched.Executor.commitCloseSlotOwner e (e.workerId worker)
      cancelStop := fun id => Sched.Executor.OwnerStop.cancel cap id }
  pure { worker := worker, pc := pc, env := env }

/-- **Install the pinned delivery route and start one accepted connection's body.** Calls `pinnedInstallAccepted`
for the verified worker, connection token and runtime environment, starts `PinnedConn.serve` over the supplied
body with `spawnPinned` on the owning worker's pinned lane, and returns the awaiting handle. -/
private def servePinnedAccepted (e : Executor cap) (c : Conn) (body : PinnedConn → Pinned Unit) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  let installed ← pinnedInstallAccepted e c
  Task.EAsync.ofAsync (spawnPinned e installed.worker
    (Pinned.run (PinnedConn.serve body installed.pc) installed.env))

/-- **Serve one connection on the carrier that currently owns it.** The opt-in for an ordinary/exclusive
accepted `Conn`: the caller holds the connection at the carrier that owns it and hands it here before starting
any body. A connection that has not been moved is owned by the carrier that accepted it; a connection moved by
`Conn.rehome` is owned by the target loop. The body runs as a `PinnedConn → Pinned Unit` computation on the
owning worker's pinned lane, and the connection's delivery route is installed with that worker's owner-only and
foreign pinned verbs before the body's first step, so every later raw or awaited completion resumes on the same
carrier.

Ownership is verified, not taken from the caller: the calling step's opaque identity must name the executor it
was given, the runtime's registration must agree that the calling thread runs that executor's lane, and the
connection's current loop id (`Conn.acceptedLoopId?`) must name the calling thread — the accepting thread for a
connection that has not been moved, the target thread after `Conn.rehome`. A foreign worker (even at the same
index of the same executor), a caller from another executor, an absent firing identity, a connection
constructed on a pinned owner route (a group listener, a pinned connect, or a born-pinned process's stdio end), and a connection that
already has a delivery route installed — served before — are refused with a typed error before the body or any
socket work.

For a connection that has not been moved, the accept chain must stay on the accepting carrier: a caller-lane
entry such as `Runtime.Spawn.spawnCallerLane` (the entry `Runtime.serveShared` uses for its accept loop) or an
owner-pinned accept keeps a parked `Listener.accept` resume on that carrier, while a general shared-root accept
resumes through the shared inject and may land on another carrier. A call from such a resumed step is
deliberately refused, not moved: the body belongs to the carrier that currently owns the connection, and the
refusal is the same one a foreign step receives.

`serveNJoin`, `serveForever`, `serveUntilStopped*`, `serveShared` and
`serveBounded` keep their existing signatures and behavior, and `Conn.serveBody` still installs the shared route
it always did; this wrapper is the explicit opt-in on the connection it is handed, not a change to those
routes.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def Conn.servePinned (e : Executor cap) (c : Conn) (body : PinnedConn → Pinned Unit) :
    Task.EAsync IO.Error Unit := do
  let handle ← servePinnedAccepted e c body
  let _ ← Task.Async.await handle
  pure ()

/-- Close a connection whose pinned installation was refused, keeping the typed refusal as the reported error
and appending any close failure as context rather than replacing it. -/
private def servePinnedJoinCloseRefusal (c : Conn) (refusal : IO.Error) :
    Task.EAsync IO.Error IO.Error := do
  let closeFailure? : Option IO.Error ←
    monadLift (show IO (Option IO.Error) from
      try
        Io.close c
        pure none
      catch closeError => pure (some closeError))
  match closeFailure? with
  | none => pure refusal
  | some closeError =>
      pure (.userError s!"{refusal}; closing the refused connection also failed: {closeError}")

/-- One accept of `servePinnedJoin`'s loop: accept from the listener, install the accepting carrier's pinned
delivery route on the connection through `servePinnedAccepted`, and launch its body without awaiting it, so a
long body never delays the next accept. A refused installation closes the accepted connection and ends the loop
with the typed refusal; every body already launched still reaches the join before the serve returns. -/
private partial def servePinnedJoinAccept (e : Executor cap) (hooks : Hooks) (l : Listener)
    (remaining : Nat) (body : PinnedConn → Pinned Unit)
    (reg : Task.Registry (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  match remaining with
  | 0 => pure ()
  | n + 1 =>
      let c ← Listener.accept l hooks
      let launched : Except IO.Error (Task.Task (Except IO.Error Unit)) ←
        try pure (.ok (← servePinnedAccepted e c body))
        catch refusal => pure (.error refusal)
      match launched with
      | .ok h =>
          monadLift (Task.Registry.add reg h)
          servePinnedJoinAccept e hooks l n body reg
      | .error refusal =>
          let reported ← servePinnedJoinCloseRefusal c refusal
          throw reported

/-- The serving program `servePinnedJoin` launches on the caller's lane: accept all `n` connections, launch
each body, and then await every launched handle. An accept failure, a refused installation or a body failure
is reported only after every body already launched has been awaited, so no body outlives the call's return; the
first serving failure stays primary, with a body failure appended as context after it. -/
private def servePinnedJoinProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (n : Nat) (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ←
    monadLift (Task.Registry.new (α := Except IO.Error Unit))
  let servingFailure? ←
    try
      servePinnedJoinAccept e hooks l n body reg
      pure (none : Option IO.Error)
    catch err => pure (some err)
  let bodyFailure? ← Task.EAsync.ofAsync (Task.Registry.joinAllFirstError reg)
  match servingFailure?, bodyFailure? with
  | some failure, some bodyError =>
      throw (.userError s!"{failure}; a served body also failed: {bodyError}")
  | some failure, none => throw failure
  | none, some bodyError => throw bodyError
  | none, none => pure ()

/-- **Serve `n` connections from one listener, each body pinned on the calling driver's carrier.** The accept
chain runs on worker `0`'s pinned lane through `Spawn.spawnCallerLaneOn`, whose `callerRootPush` keeps a parked
`Listener.accept` resume on that lane, so the thread that accepted a connection and the thread that installs its
pinned delivery route are the same. Each accepted connection is handed to `servePinnedAccepted`, which verifies
ownership, refuses a connection constructed on a pinned owner route or already served, installs worker `0`'s
pinned delivery route before the body's first step, and spawns the `PinnedConn → Pinned Unit` body on that
carrier. Bodies are launched as connections are accepted, not awaited between accepts: the loop accepts all `n`
connections, then awaits every body handle before returning, and reports the first failure after every launched
body has finished. A body runs through `PinnedConn.serve`'s lifetime rule, so its connection is closed when the
body returns or fails.

The route's precondition: the listener is bound on the calling driver's own carrier loop — the loop whose owner
thread drains worker `0`'s lane. `servePinnedAccepted` requires the calling thread to be the connection's
accepted loop owner, so a listener bound on another loop is refused with its typed refusal rather than
misdelivered; the refusal closes that accepted connection and stops the serve after every already launched body
has been awaited.

The listener is not closed by this route: like `serveNJoin`, it accepts `n` connections and returns, and the
caller owns the listener's close.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def servePinnedJoin (e : Executor cap) (hooks : Hooks) (l : Listener) (n : Nat)
    (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  let handle ← monadLift (Spawn.spawnCallerLaneOn e none (servePinnedJoinProgram e hooks l n body))
  let _ ← Task.Async.await handle
  pure ()

/-- The refusal a pinned filesystem-path connect's owner checks report. A local failure of the producer rather
than a libuv cause: the calling step or the connection's returned identity could not be verified against the
supplied executor and worker. -/
private def connectPipePinnedRefusal (detail : String) : Io.ConnectFailure :=
  .local s!"Runtime.connectPipePinned: {detail}"

/-- Run one `BaseIO` action inside the producer's `ConnectFailure` channel, reporting a raised error as the local
cause it is. -/
private def liftConnectBaseIO {α : Type} (act : BaseIO α) : Task.EAsync Io.ConnectFailure α :=
  ⟨fun k ctx => do
    let r ← try pure (.ok (← (liftM act : IO α)))
      catch err => pure (.error (connectPipePinnedRefusal (toString err)))
    k r ctx⟩

/-- Run one `IO` action inside a producer's `ConnectFailure` channel, reporting a raised error as the local cause
its refusal constructor names. -/
private def liftConnectIO {α : Type} (refusal : String → Io.ConnectFailure) (act : IO α) :
    Task.EAsync Io.ConnectFailure α :=
  ⟨fun k ctx => do
    let r ← try pure (.ok (← act))
      catch err => pure (.error (refusal (toString err)))
    k r ctx⟩

/-- **Connect to a filesystem-path socket, born pinned on the calling step's own carrier.** The path-endpoint
counterpart of the TCP pinned connect's producer surface: the connect registers on the calling thread's carrier
loop, the connection's delivery route is published before this returns, and the handle's owner is the route
capability of the lane that ran the connect — the executor's opaque token and the normalized worker index, taken
from the calling step's own firing identity. Every operation on the returned `PinnedConn` requires that owner, so
an operation attempted on another carrier is refused with the owner error. This is the only public `PinnedConn`
producer for a UDS connection.

The caller supplies the executor because the connection's liveness check reads it (`e.isStopping`) and the
owner's stop capability is that executor's worker capability. Ownership is verified, not assumed: the calling
step's opaque identity must name `e`'s executor, the runtime's registration for the calling thread must agree that
it runs that executor's lane, and the `(token, owner)` the pinned connect returns must equal `(ownerToken e,
worker)`. An absent identity, another executor's lane at the same worker index, a thread not registered as the
executor's lane, and a mismatched returned identity are each refused as a local `ConnectFailure` before a
`PinnedConn` is constructed; the opaque token is never printed. The connect's own failures — validation, loop,
deadline and libuv causes — pass through from `Io.connectPipePinnedChecked` unchanged.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectPipePinned (e : Executor cap) (path : ByteArray) (timeoutMs : UInt32 := 10000) :
    Task.EAsync Io.ConnectFailure PinnedConn := do
  let callerLocal ← Task.EAsync.ofAsync Task.Async.«local»
  -- The caller's lane must name the supplied executor; an equal worker index of another executor is not
  -- ownership.
  let lane? ← Task.EAsync.ofAsync stepOwnerLane?
  let token := Sched.Executor.ownerToken e
  let worker ←
    match lane? with
    | none =>
        throw (.local (connectPinnedOwnerNoIdentityMessage "Runtime.connectPipePinned"))
    | some (laneToken, laneWorker) =>
        if Sched.Executor.OwnerToken.same laneToken token then pure laneWorker
        else throw (.local (connectPinnedOwnerWrongExecutorMessage "Runtime.connectPipePinned"))
  let cap := e.ownerStop (e.workerId worker)
  -- The runtime's registration for the calling thread is the only thread fact the lane check consults: a
  -- context that claims this executor's lane but is not running on it is refused.
  match ← liftConnectBaseIO (Sched.Executor.OwnerStop.firesOnRegisteredLane? cap) with
  | some true => pure ()
  | _ =>
      throw (.local (connectPinnedOwnerNotRegisteredMessage "Runtime.connectPipePinned"))
  let (c, ownerToken, owner) ← Io.connectPipePinnedChecked path timeoutMs
  unless Sched.Executor.OwnerToken.same ownerToken token && owner == worker do
    throw (.local (connectPinnedOwnerIdentityMismatchMessage "Runtime.connectPipePinned"))
  let routeLive : IO Bool := do return !(← e.isStopping)
  let pc ← liftConnectIO connectPipePinnedRefusal (PinnedConn.ofConn c worker token
    (pinnedForeignPush e worker) (pinnedOwnerPush e worker)
    (pinnedForeignAdmissionPush e worker) (pinnedForeignAdmissionPush e) routeLive
    (registeredOnOwnerLane cap)
    (Sched.Executor.OwnerStop.register cap)
    (Sched.Executor.OwnerStop.registerStrict cap)
    (Sched.Executor.OwnerStop.commit cap)
    (Sched.Executor.OwnerStop.commitOwner cap)
    (Sched.Executor.registerCloseSlot e (e.workerId worker))
    (Sched.Executor.commitCloseSlotOwner e (e.workerId worker))
    (fun id => Sched.Executor.OwnerStop.cancel cap id) (e.taskLifecycle?) callerLocal)
  pure pc

/-- **The outcome of one outbound pinned connection episode.** Two arms, not a boolean: a consumer's retry
loop distinguishes a body that ended with the connection finished from a connection that was lost and must be
dialled again. The distinction is a stated consumer requirement, so narrowing it to one arm or a boolean
changes the contract.

`done value` means the body returned its own result and the connection is finished; `lost cause` carries the
typed `IO.Error` cause of an episode that did not end normally, including a body that returned or threw an
error on the pinned channel, and is the arm that tells the retry loop to redial. -/
inductive PinnedBodyExit (α : Type) where
  /-- The body ended normally on its own, and the connection is done. -/
  | done (value : α)
  /-- The episode was lost with a typed cause, and the caller redials. -/
  | lost (cause : IO.Error)

/-- The refusal a pinned TCP connect-and-run producer's owner checks report. A local failure of the producer
rather than a libuv cause: the calling step or the connection's returned identity could not be verified against
the supplied executor and worker. -/
private def connectPinnedRefusal (detail : String) : Io.ConnectFailure :=
  .local s!"Runtime.connectPinned: {detail}"

/-- Run one `BaseIO` action inside the connect-and-run producer's `ConnectFailure` channel, reporting a raised
error as the local cause it is. -/
private def liftConnectPinnedBaseIO {α : Type} (act : BaseIO α) :
    Task.EAsync Io.ConnectFailure α :=
  ⟨fun k ctx => do
    let r ← try pure (.ok (← (liftM act : IO α)))
      catch err => pure (.error (connectPinnedRefusal (toString err)))
    k r ctx⟩

/-- Run a pinned body step without letting its `IO.Error` channel escape the producer: both the returned
`.error` value and a thrown computation failure arrive as an `Except` value so the connection is still closed
before the episode outcome is reported. -/
private def capturePinnedBody {α : Type} (a : Task.EAsync IO.Error α) :
    Task.EAsync Io.ConnectFailure (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok (.ok v)
    | .error e => .ok (.error e)) ctx') ctx⟩

/-- Run one `IO` action, reporting a raised exception as an `Except` value rather than on the producer's
`ConnectFailure` channel; used for the episode's unconditional close. -/
private def captureConnectIO {α : Type} (act : IO α) :
    Task.EAsync Io.ConnectFailure (Except IO.Error α) :=
  ⟨fun k ctx => do
    let r ← try pure (.ok (← act))
      catch err => pure (.error err)
    k (.ok r) ctx⟩

/-- **Dial a TCP connection born pinned on the verified owner lane, run a pinned body for its whole episode,
and close the connection when the body exits.** One call is one connection episode: dial, body and close
happen together, the body closure is the caller's reusable value, and this route retains or serializes no
episode state, so an outer unpinned retry loop calls it again per episode with the same body closure.

Placement is keyed to the lane executing the call: the route takes no worker parameter; the worker index comes from
the calling step's opaque firing identity (`Ctx.currentOwnerLane?`), and the supplied executor's token must match that identity's,
never read from the writable worker metadata. Ownership is verified exactly as `connectPipePinned` verifies it: the calling step's identity must name `e`'s
executor, the runtime's registration for the calling thread must agree that it runs that executor's lane, and the
`(token, owner)` `Io.connectPinnedChecked` returns must equal `(ownerToken e, worker)`. An absent identity, another
executor's lane at the same worker index, a thread not registered as the executor's lane, and a mismatched
returned identity are each refused as a local `ConnectFailure` before a `PinnedConn` is constructed. The dial goes
through `Io.connectPinnedChecked`, so the connection is born pinned and its delivery route is published before the dial returns and before the body's first step; dial failures — validation, loop, deadline and libuv causes — travel on `Io.ConnectFailure` unchanged.

The body runs on that firing lane through the same `PinnedEnv` the serving routes build, and the route is composable with `Pinned.placeOn`: the episode's `PinnedEnv` carries the handler's own executor token and pinned-lane pushes,
so the body may call `Pinned.placeOn worker policy` to place a sub-body on another worker's pinned lane (strict refusal, or `PlacementPolicy.rerouteShared` through the calling step's shared route) and resume on the connection owner lane repeatedly;
the `PinnedConn` handle stays live across as many dispatches as the episode has, and nothing in this route serializes or retains that state.

The result is the two-arm `PinnedBodyExit`: a body that returns `.ok v` reports `.done v`; a body that returns
`.error e` on the pinned `MonadExcept IO.Error` channel, or whose computation fails or throws an `IO.Error`
(for example the owner's executor closing under it), reports `.lost e` — everything that is not a normal body
return is the redial arm, and a body-internal failure the caller does not want treated as redial is the body's
to catch and encode in its return value. Body exit closes the connection on both arms, mirroring
`PinnedConn.serve`'s close-on-return-and-failure rule; a close failure on the `.done` arm reports `.lost` with
the close error, and on an already-`.lost` arm is appended to the body's cause. **Entry-form classification:** loop-required — the calling step must carry its owner-lane identity and the calling thread must own a registered carrier loop; the dial through `Io.connectPinnedChecked` refuses an absent identity, another lane's identity, or no loop rather than falling back to the default context; see `docs/interface.md` §8.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectPinned (e : Executor cap) (addr : Std.Net.SocketAddress) (timeoutMs : UInt32 := 10000)
    (body : PinnedConn → Pinned (Except IO.Error α)) :
    Task.EAsync Io.ConnectFailure (PinnedBodyExit α) := do
  let callerLocal ← Task.EAsync.ofAsync Task.Async.«local»
  -- The caller's lane must name the supplied executor; an equal worker index of another executor is not
  -- ownership.
  let lane? ← Task.EAsync.ofAsync stepOwnerLane?
  let token := Sched.Executor.ownerToken e
  let worker ←
    match lane? with
    | none =>
        throw (.local (connectPinnedOwnerNoIdentityMessage "Runtime.connectPinned"))
    | some (laneToken, laneWorker) =>
        if Sched.Executor.OwnerToken.same laneToken token then pure laneWorker
        else throw (.local (connectPinnedOwnerWrongExecutorMessage "Runtime.connectPinned"))
  let cap := e.ownerStop (e.workerId worker)
  -- The runtime's registration for the calling thread is the only thread fact the lane check consults: a
  -- context that claims this executor's lane but is not running on it is refused.
  match ← liftConnectPinnedBaseIO (Sched.Executor.OwnerStop.firesOnRegisteredLane? cap) with
  | some true => pure ()
  | _ =>
      throw (.local (connectPinnedOwnerNotRegisteredMessage "Runtime.connectPinned"))
  let (c, ownerToken, owner) ← Io.connectPinnedChecked addr timeoutMs
  unless Sched.Executor.OwnerToken.same ownerToken token && owner == worker do
    throw (.local (connectPinnedOwnerIdentityMismatchMessage "Runtime.connectPinned"))
  let routeLive : IO Bool := do return !(← e.isStopping)
  let pc ← liftConnectIO connectPinnedRefusal (PinnedConn.ofConn c worker token
    (pinnedForeignPush e worker) (pinnedOwnerPush e worker)
    (pinnedForeignAdmissionPush e worker) (pinnedForeignAdmissionPush e) routeLive
    (registeredOnOwnerLane cap)
    (Sched.Executor.OwnerStop.register cap)
    (Sched.Executor.OwnerStop.registerStrict cap)
    (Sched.Executor.OwnerStop.commit cap)
    (Sched.Executor.OwnerStop.commitOwner cap)
    (Sched.Executor.registerCloseSlot e (e.workerId worker))
    (Sched.Executor.commitCloseSlotOwner e (e.workerId worker))
    (fun id => Sched.Executor.OwnerStop.cancel cap id) (e.taskLifecycle?) callerLocal)
  let env : PinnedEnv :=
    { owner := worker
      executorToken := token
      lifecycle := e.taskLifecycle?
      «local» := callerLocal
      cleanupPush := pinnedForeignPush e worker
      ownerPush := pinnedOwnerPush e worker
      admissionPush := pinnedForeignAdmissionPush e worker
      pinnedPush := pinnedForeignAdmissionPush e
      routeLive := routeLive
      ownerLaneRegistered := registeredOnOwnerLane cap
      closedFlag := some (PinnedConn.toImpl pc).closedFlag
      onStopItem := Sched.Executor.OwnerStop.register cap
      onStopItemStrict := Sched.Executor.OwnerStop.registerStrict cap
      commitStop := Sched.Executor.OwnerStop.commit cap
      commitStopOwner := Sched.Executor.OwnerStop.commitOwner cap
      registerCloseSlot := Sched.Executor.registerCloseSlot e (e.workerId worker)
      commitCloseSlotOwner := Sched.Executor.commitCloseSlotOwner e (e.workerId worker)
      cancelStop := fun id => Sched.Executor.OwnerStop.cancel cap id }
  -- The verified calling step is the owner lane, and the dial's continuation resumes there, so the body runs
  -- inline on that lane and its continuations stay on the owner.
  let bodyOutcome ← capturePinnedBody (Pinned.run (body pc) env)
  let closeOutcome ← captureConnectIO (Io.close c)
  match closeOutcome with
  | .ok () =>
      Task.EAsync.ofAsync (Task.Async.ofIO (PinnedConn.markClosed pc))
  | .error _ => pure ()
  match bodyOutcome, closeOutcome with
  | .ok (.ok v), .ok () => pure (.done v)
  | .ok (.ok _), .error closeError => pure (.lost closeError)
  | .ok (.error bodyError), .ok () => pure (.lost bodyError)
  | .ok (.error bodyError), .error closeError =>
      pure (.lost (.userError s!"{bodyError}; closing the connection also failed: {closeError}"))
  | .error bodyError, .ok () => pure (.lost bodyError)
  | .error bodyError, .error closeError =>
      pure (.lost (.userError s!"{bodyError}; closing the connection also failed: {closeError}"))

/-- **Run a shared handler on its connection**, keeping the close-on-exit lifetime rule. The launch supplies the
route: `Conn.serveBody` publishes the first step's shared-route verb on an exclusive connection, so the
group-shared route's launch on the shared inject enqueues a raw completion for a carrier rather than running it on
the loop thread — the pinned group route installs its accepting worker's lane before the first step instead —
while the caller-owned route's `Spawn.spawnCallerLane` places this on worker `0`'s pinned lane with `callerRootPush`,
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
  /-- Whether a pinned caller-owned serve accepted a connection after worker `0`'s lane closed admission: the
  connection is retired with no body and the serving call reports the typed stopped-lane refusal. -/
  closedAdmission : Std.Mutex Bool

private def GroupListeners.new : IO GroupListeners :=
  return ⟨← Std.Mutex.new ([] : List Listener), ← Std.Mutex.new (none : Option IO.Error),
    ← Std.Mutex.new (none : Option IO.Error), ← Std.Mutex.new false⟩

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

/-- Mark that a pinned caller-owned serve admitted a connection after closed admission and reports the typed
stopped-lane refusal. -/
private def GroupListeners.recordClosedAdmission (g : GroupListeners) : IO Unit :=
  g.closedAdmission.atomically do set true

/-- Whether closed admission was observed on this serving run. -/
private def GroupListeners.closedAdmission? (g : GroupListeners) : IO Bool :=
  g.closedAdmission.atomically do return (← get)

/-- Stop every member's accept side. `callerWorker?` names the carrier the stop is issued from, and each
listener's parked accept is delivered through the verb of that identity: a listener this carrier owns takes its
registered owner route, and a sibling's takes that sibling lane's foreign verb, which sets the readiness bit and
broadcasts so the sibling's loop is woken. A stopping executor has closed foreign admission, so every listener
takes its registered owner route there and the parked accept's continuation is queued for the owner drain rather
than refused and dropped. A caller that claims no carrier identity is `none`, and is treated as foreign for
every listener while the executor still admits work: the owner-only verb is safe only on the listener's own
carrier.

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
      else if ← e.isStopping then
        -- Built without an identity, and the executor has closed admission for new work: deliver through the
        -- listener's registered accept route so the continuation is queued on its owner route and drained.
        l.abortAccept
      else
        l.abortAcceptForeign (fun it => do
          match ← Sched.Executor.tryPushPinnedRaw e l.ownerWorker (Task.Item.sendable it).val with
          | .accepted => pure ()
          | .refused =>
              -- The stop closed admission before publishing its flag: deliver through the owner-keyed close
              -- hook while the stop section is still taking registrations, and otherwise onto the owner lane
              -- the close drain takes, so the parked continuation is never dropped with the refused item.
              let cap := e.ownerStop (e.workerId l.ownerWorker)
              match ← Sched.Executor.OwnerStop.register cap it with
              | some id =>
                  let _ ← Sched.Executor.OwnerStop.commit cap id it
                  pure ()
              | none =>
                  Sched.Executor.pushPinnedOwnerRaw e l.ownerWorker (Task.Item.sendable it).val)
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

/-- The group's admission state: the finite reservation left (if any) and how many accepted connections were
refused. One lock guards both, and the quota check, `Drain.admit`, the slot reservation and the terminal
`stopAccepting` for the last slot happen under it. The lock order is this state's mutex then the drain's. -/
private structure GroupAdmissionState where
  remaining : Option Nat
  refusals : Nat := 0

private structure GroupAdmission where
  state : Std.Mutex GroupAdmissionState

private def GroupAdmission.new (count? : Option Nat) : IO GroupAdmission :=
  return ⟨← Std.Mutex.new { remaining := count?, refusals := 0 }⟩

private inductive GroupAdmitResult where
  | admitted (ticket : Drain.Ticket) (exhausted : Bool)
  | refused

/-- Admit one accepted connection atomically against the group's finite quota and its drain episode. The
cancel action closes the connection when an abort policy ever requests cancellation; `.settle` does not run it. -/
private def GroupAdmission.admit (a : GroupAdmission) (drain : Drain) (onCancel : IO Unit) :
    IO GroupAdmitResult :=
  a.state.atomically do
    let st ← get
    match st.remaining with
    | some 0 =>
        set { st with refusals := st.refusals + 1 }
        return .refused
    | _ =>
        let admission ← liftM (Drain.admit drain onCancel : IO Drain.Admission)
        match admission with
        | .refused =>
            set { st with refusals := st.refusals + 1 }
            return .refused
        | .accepted ticket =>
            match st.remaining with
            | none => return .admitted ticket false
            | some n =>
                let n' := n - 1
                set { st with remaining := some n' }
                if n' == 0 then
                  liftM (Drain.stopAccepting drain)
                  return .admitted ticket true
                else
                  return .admitted ticket false

private def GroupAdmission.isExhausted (a : GroupAdmission) : IO Bool :=
  a.state.atomically do
    let st ← get
    return match st.remaining with
      | some 0 => true
      | _ => false

/-- One listener's accepted connections, each paired with its admitted drain ticket. Handles are kept newest
first, the order `Task.Registry.joinAllFirstError` used for the same pin. -/
private structure GroupTicketHandles where
  state : Std.Mutex (List (Drain.Ticket × Task.Task (Except IO.Error Unit)))

private def GroupTicketHandles.new : IO GroupTicketHandles :=
  return ⟨← Std.Mutex.new ([] : List (Drain.Ticket × Task.Task (Except IO.Error Unit)))⟩

private def GroupTicketHandles.add (p : GroupTicketHandles) (ticket : Drain.Ticket)
    (h : Task.Task (Except IO.Error Unit)) : IO Unit :=
  p.state.atomically do
    set ((ticket, h) :: (← get))

private def GroupTicketHandles.take (p : GroupTicketHandles) :
    IO (List (Drain.Ticket × Task.Task (Except IO.Error Unit))) :=
  p.state.atomically do
    let xs ← get
    set ([] : List (Drain.Ticket × Task.Task (Except IO.Error Unit)))
    return xs

/-- Await every paired body handle to its terminal, settle its ticket once after that terminal is observed,
and keep the first body error in the list's order. Every handle is awaited even after a failure. -/
private def drainGroupTicketHandles (p : GroupTicketHandles) :
    Task.EAsync IO.Error (Option IO.Error) := do
  let hs ← monadLift p.take
  hs.foldlM (fun first entry => do
    let (ticket, h) := entry
    let outcome ← Task.EAsync.ofAsync (Task.Async.await h)
    let _ ← monadLift (Drain.Ticket.settle ticket)
    match outcome with
    | .ok () => pure first
    | .error bodyError => pure (if first.isNone then some bodyError else first))
    (none : Option IO.Error)

/-- Close one accepted connection best effort, reporting a close failure as a value. -/
private def closeAcceptedConnection (c : Conn) : IO (Option IO.Error) := do
  try
    Io.close c
    pure none
  catch closeError => pure (some closeError)

/-- Accept until the group's shared count reaches zero, or without a bound when `count?` is `none`. A stopped
accept is how this loop learns the group is finished, but only when the stop was deliberate; an operational
accept failure stops the siblings and is rethrown so the group reports it instead of returning a short run as
a clean finish. The bodies it already launched are paired with their drain tickets in `pairs` and drained by
the caller.

The loop's own continuation is delivered on the accepting worker's pinned lane, so it cannot be stolen off
that carrier. The `launch` closure is what places the body: the pinned route installs the connection's owner
delivery before the body's first step and enqueues that step on the same lane; the shared route spawns it on
the shared inject. -/
private partial def groupAcceptLoop (e : Executor cap) (worker : Nat) (l : Listener)
    (group : GroupListeners) (admission : GroupAdmission) (drain : Drain)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    (pairs : GroupTicketHandles) : Task.EAsync IO.Error Unit := do
  let exhausted ← monadLift admission.isExhausted
  if exhausted then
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
          monadLift (Drain.stopAccepting drain)
          monadLift (group.abortAccepts e (some worker))
          throw acceptError
    | .ok c =>
        -- The pinned lane is named by this worker's index. The connection must be the one that loop
        -- accepted, so the enqueue and the body's first step cannot silently land on another carrier.
        let owner? ← monadLift (Conn.acceptedLoopId? c)
        let expected? ← monadLift (Listener.acceptedLoopId? l)
        unless owner? == expected? do
          throw (.userError serveGroupConnectionAnotherLoopMessage)
        let admitted ← monadLift (admission.admit drain (Io.close c))
        match admitted with
        | .refused =>
            let closeFailure? ← monadLift (closeAcceptedConnection c)
            match closeFailure? with
            | none => pure ()
            | some closeError =>
                monadLift (group.recordTerminalError closeError)
                monadLift (Drain.stopAccepting drain)
            monadLift (group.abortAccepts e (some worker))
            groupAcceptLoop e worker l group admission drain launch pairs
        | .admitted ticket exhaustedNow =>
            let launched : Except IO.Error (Task.Task (Except IO.Error Unit)) ←
              try pure (.ok (← launch worker c))
              catch launchError => pure (.error launchError)
            match launched with
            | .ok h =>
                monadLift (pairs.add ticket h)
                if exhaustedNow then
                  monadLift (group.abortAccepts e (some worker))
                groupAcceptLoop e worker l group admission drain launch pairs
            | .error launchError =>
                monadLift (group.recordTerminalError launchError)
                monadLift (Drain.stopAccepting drain)
                monadLift (group.abortAccepts e (some worker))
                let closeFailure? ← monadLift (closeAcceptedConnection c)
                let _ ← monadLift (Drain.Ticket.settle ticket)
                match closeFailure? with
                | none => throw launchError
                | some closeError =>
                    throw (.userError
                      s!"{launchError}; closing the connection also failed: {closeError}")

/-- Serve one group listener on the carrier that bound it. After the accept loop stops, the listener is closed
before its paired body handles are awaited, so a pending backlog connection is refused promptly. Every paired
handle is awaited to its terminal and its ticket settled once after that terminal is observed; the first body
error is recovered as the listener's own failure when the accept loop did not itself fail. -/
private def serveGroupListener (e : Executor cap) (worker : Nat) (l : Listener)
    (group : GroupListeners) (admission : GroupAdmission) (drain : Drain)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    : Task.EAsync IO.Error Unit := do
  let pairs ← monadLift GroupTicketHandles.new
  let acceptFailure? ←
    try
      groupAcceptLoop e worker l group admission drain launch pairs
      pure (none : Option IO.Error)
    catch acceptError => pure (some acceptError)
  monadLift (show IO Unit from try Listener.close l catch _ => pure ())
  let bodyFailure? ← drainGroupTicketHandles pairs
  match acceptFailure?, bodyFailure? with
  | some acceptError, _ => throw acceptError
  | none, some bodyError => throw bodyError
  | none, none => pure ()

private def recordGroupReport (cell : Std.Mutex (Option Drain.Report)) (r : Drain.Report) : IO Unit :=
  cell.atomically do
    let current ← get
    if current.isNone then set (some r)

private def closeAndRecordGroupDrain (drain : Drain)
    (cell : Std.Mutex (Option Drain.Report)) : Task.EAsync IO.Error Unit := do
  let report ← Task.EAsync.ofAsync (Drain.close drain .settle)
  monadLift (recordGroupReport cell report)

private def groupBootstrap (e : Executor cap) (p worker : Nat)
    (addr : Std.Net.SocketAddress) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (launch : Nat → Conn → Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    (start : GroupStart) (group : GroupListeners) (admission : GroupAdmission) (drain : Drain)
    (reportCell : Std.Mutex (Option Drain.Report)) :
    Task.EAsync IO.Error Unit := do
  match ← monadLift (groupAcquire e worker p addr forceHandoff start group) with
  | .error acquireError =>
      monadLift (Drain.stopAccepting drain)
      closeAndRecordGroupDrain drain reportCell
      throw acquireError
  | .ok none =>
      monadLift (Drain.stopAccepting drain)
      closeAndRecordGroupDrain drain reportCell
      throw (IO.userError "Runtime.serveGroupCarriers: startup produced no listener")
  | .ok (some (l, cfg)) =>
      let announceFailure? ←
        if worker == 0 then
          let outcome : Except IO.Error Unit ←
            monadLift (show IO (Except IO.Error Unit) from
              try
                let route ← Listener.routeOf l
                announce cfg.addr route
                pure (.ok ())
              catch annError => pure (.error annError))
          match outcome with
          | .ok () => pure (none : Option IO.Error)
          | .error annError => pure (some annError)
        else pure (none : Option IO.Error)
      match announceFailure? with
      | some annError =>
          monadLift (Drain.stopAccepting drain)
          monadLift (group.abortAccepts e (some worker))
          monadLift (show IO Unit from try Listener.close l catch _ => pure ())
          closeAndRecordGroupDrain drain reportCell
          throw annError
      | none =>
          let serviceFailure? ←
            try
              serveGroupListener e worker l group admission drain launch
              pure (none : Option IO.Error)
            catch serveError =>
              monadLift (Drain.stopAccepting drain)
              monadLift (group.abortAccepts e (some worker))
              pure (some serveError)
          monadLift (Drain.stopAccepting drain)
          let closeFailure? ←
            try
              closeAndRecordGroupDrain drain reportCell
              pure (none : Option IO.Error)
            catch closeError => pure (some closeError)
          match serviceFailure?, closeFailure? with
          | some serveError, _ => throw serveError
          | none, some closeError => throw closeError
          | none, none => pure ()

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
    (drain? : Option Drain) (caller? : Option Nat) (a : Task.EAsync IO.Error α) :
    Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    a.step (fun r ctx' => do
      match r with
      | .error err =>
          group.recordTerminalError err
          match drain? with
          | some drain => Drain.stopAccepting drain
          | none => pure ()
          -- Every member is stopped; a refused stop is recorded for the public call, which reports it after its
          -- carrier cleanup, while the handler's error still delivers through `k` so the wrapper closes the
          -- connection.
          group.abortAccepts e caller?
      | .ok _ => pure ()
      k r ctx') ctx⟩

/-- A raw body exception: record the terminal error, stop admission and every acceptor, close the connection
explicitly, and report the error the body's terminal carries. -/
private def groupRawFailure (e : Executor cap) (group : GroupListeners) (drain : Drain)
    (caller? : Option Nat) (c : Conn) (err : IO.Error) : IO IO.Error := do
  group.recordTerminalError err
  Drain.stopAccepting drain
  group.abortAccepts e caller?
  let closeFailure? ← closeAcceptedConnection c
  pure (match closeFailure? with
    | none => err
    | some closeError =>
        .userError s!"{err}; closing the connection also failed: {closeError}")

/-- The pinned body launch's failure report: the body is wrapped, so the report runs on the connection's owner
before `PinnedConn.serve` closes the connection. -/
private def groupReportPinned (e : Executor cap) (group : GroupListeners) (drain : Drain) (worker : Nat)
    (body : PinnedConn → Pinned Unit) (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun env =>
    groupReportFailure e group (some drain) (some worker) (Pinned.run (body pc) env)

/-- The caller-owned pinned serve body's failure report: the body is wrapped, so the report runs on the
connection's owner before `PinnedConn.serve` closes the connection. There is no group drain: the accept loop
stops through the listener's accept side. -/
private def groupReportPinnedServing (e : Executor cap) (group : GroupListeners) (worker : Nat)
    (body : PinnedConn → Pinned Unit) (pc : PinnedConn) : Pinned Unit :=
  Pinned.ofRun fun env =>
    groupReportFailure e group none (some worker) (Pinned.run (body pc) env)

/-- The shared body launch's failure report: the body is wrapped, so the report runs on the completing carrier
before `Conn.serveBody` closes the connection. The completing carrier is not necessarily the accepting one, so
the stop names no caller and takes the foreign-safe verb for every listener. -/
private def groupReportShared (e : Executor cap) (group : GroupListeners) (drain? : Option Drain)
    (body : Shared (Except IO.Error Unit)) : Shared (Except IO.Error Unit) :=
  Shared.ofAsync (groupReportFailure e group drain? none (Shared.toAsync body))

/-- Spawn a group body task on `worker`'s pinned lane with a step-failure handler, so a raw body exception
closes the connection, reports the group failure, and settles the task cell through its normal completion path. -/
private def spawnGroupPinned {α : Type} (e : Executor cap) (worker : Nat)
    (a : Task.Async α) (onRaw : IO.Error → IO α) : Task.Async (Task.Task α) :=
  ⟨fun k ctx => do
    let cell ← (Task.Join.new : IO (Task.Join α))
    let taskRef ← IO.mkRef (none : Option (Task.Task α))
    let handler : IO.Error → IO Unit := fun err => do
      let outcome ← onRaw err
      match ← taskRef.get with
      | some h => Task.settleCompleted h (sharedPush e) outcome
      | none => pure ()
    let cancel ← Task.Cancel.freshCleanup handler
    let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
    let h : Task.Task α := ⟨cell, cancel⟩
    taskRef.set (some h)
    let it := Task.Item.ofIndexed (some cancel)
      (fun i => do
        match e.taskLifecycle? with
        | some lc => lc.noteFirstFire
        | none => pure ()
        a.step (fun v ctx' => Task.settleCompleted h ctx'.resume v)
          { ctx.rebind i with cancel := cancel, lifecycle := e.taskLifecycle? })
    pinnedOwnerPush e worker it
    match e.taskLifecycle? with
    | some lc => lc.noteSpawn
    | none => pure ()
    k h ctx⟩

/-- Spawn a group shared body on the shared inject with the same step-failure handling as `spawnGroupPinned`. -/
private def spawnGroupShared {α : Type} (e : Executor cap) (a : Task.Async α)
    (onRaw : IO.Error → IO α) : IO (Task.Task α) := do
  let cell ← (Task.Join.new : IO (Task.Join α))
  let taskRef ← IO.mkRef (none : Option (Task.Task α))
  let handler : IO.Error → IO Unit := fun err => do
    let outcome ← onRaw err
    match ← taskRef.get with
    | some h => Task.settleCompleted h (sharedPush e) outcome
    | none => pure ()
  let cancel ← Task.Cancel.freshCleanup handler
  let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
  let h : Task.Task α := ⟨cell, cancel⟩
  taskRef.set (some h)
  let it := Task.Item.ofIndexed (some cancel)
    (fired cancel e a (fun v ctx => Task.settleCompleted h ctx.resumeShared v))
  match ← Sched.Executor.tryPushInjectRaw e (Task.Item.sendable it).val with
  | .accepted =>
      match e.taskLifecycle? with
      | some lc => lc.noteSpawn
      | none => pure ()
  | .refused => throw Sched.Executor.closedSharedError
  return h

/-- The pinned body launch for the group route: install the accepting worker's delivery route before the first
step, then enqueue that step on the same worker's lane. -/
private def groupLaunchedPinned (e : Executor cap) (body : PinnedConn → Pinned Unit) (group : GroupListeners)
    (drain : Drain) (worker : Nat) (c : Conn) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  let callerLocal ← Task.EAsync.ofAsync Task.Async.«local»
  let routeLive : IO Bool := do return !(← e.isStopping)
  let cap := e.ownerStop (e.workerId worker)
  let delivery : Except IO.Error Unit ←
    monadLift (show IO (Except IO.Error Unit) from
      try
        Conn.setDelivery c (pinnedOwnerPush e worker) (pinnedForeignPush e worker)
          (some (pinnedForeignAdmissionPush e worker))
          (some fun item => do
            match ← Sched.Executor.OwnerStop.register cap item with
            | some _ => return .accepted
            | none   => return .refused)
          (some cap)
        pure (.ok ())
      catch deliveryError => pure (.error deliveryError))
  match delivery with
  | .error deliveryError => throw deliveryError
  | .ok () =>
      let onRaw : IO.Error → IO (Except IO.Error Unit) := fun err => do
        let settled ← groupRawFailure e group drain (some worker) c err
        pure (.error settled)
      let pc ← monadLift (PinnedConn.ofConn c worker (Sched.Executor.ownerToken e)
        (pinnedForeignPush e worker) (pinnedOwnerPush e worker)
        (pinnedForeignAdmissionPush e worker) (pinnedForeignAdmissionPush e) routeLive
        (registeredOnOwnerLane cap)
        (Sched.Executor.OwnerStop.register cap)
        (Sched.Executor.OwnerStop.registerStrict cap)
        (Sched.Executor.OwnerStop.commit cap)
        (Sched.Executor.OwnerStop.commitOwner cap)
        (Sched.Executor.registerCloseSlot e (e.workerId worker))
        (Sched.Executor.commitCloseSlotOwner e (e.workerId worker))
        (fun id => Sched.Executor.OwnerStop.cancel cap id) (e.taskLifecycle?) callerLocal)
      Task.EAsync.ofAsync (spawnGroupPinned e worker
        (Pinned.run
          (PinnedConn.serve (groupReportPinned e group drain worker body) pc)
          { owner := worker
            executorToken := Sched.Executor.ownerToken e
            lifecycle := e.taskLifecycle?
            «local» := callerLocal
            cleanupPush := pinnedForeignPush e worker
            ownerPush := pinnedOwnerPush e worker
            admissionPush := pinnedForeignAdmissionPush e worker
            pinnedPush := pinnedForeignAdmissionPush e
            routeLive := routeLive
            ownerLaneRegistered := registeredOnOwnerLane cap
            closedFlag := some (PinnedConn.toImpl pc).closedFlag
            onStopItem := Sched.Executor.OwnerStop.register cap
            onStopItemStrict := Sched.Executor.OwnerStop.registerStrict cap
            commitStop := Sched.Executor.OwnerStop.commit cap
            commitStopOwner := Sched.Executor.OwnerStop.commitOwner cap
            registerCloseSlot := Sched.Executor.registerCloseSlot e (e.workerId worker)
            commitCloseSlotOwner := Sched.Executor.commitCloseSlotOwner e (e.workerId worker)
            cancelStop := fun id => Sched.Executor.OwnerStop.cancel cap id })
        onRaw)

/-- The shared body launch for the group route: spawn the handler on the shared inject and install no delivery
route, so the connection keeps no pinned owner and an awaited completion falls through to the shared route. -/
private def groupLaunchedShared (e : Executor cap) (body : Conn → Shared (Except IO.Error Unit))
    (group : GroupListeners) (drain : Drain) (_worker : Nat) (c : Conn) :
    Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)) := do
  let onRaw : IO.Error → IO (Except IO.Error Unit) := fun err => do
    let settled ← groupRawFailure e group drain none c err
    pure (.error settled)
  let started : Except IO.Error (Task.Task (Except IO.Error Unit)) ←
    monadLift (show IO (Except IO.Error (Task.Task (Except IO.Error Unit))) from
      try
        pure (.ok (← spawnGroupShared e
          (serveSharedBody (fun c' => groupReportShared e group (some drain) (body c')) c) onRaw))
      catch launchError => pure (.error launchError))
  match started with
  | .error launchError => throw launchError
  | .ok h => return h

/-- The group-route body common to the pinned default and its shared counterpart. The launch is built from the
group, so a body's failure report has the group in hand at the point the body produces its outcome. -/
private def serveGroupWith (e : Executor cap) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (mkLaunch : GroupListeners → Drain → Nat → Conn →
      Task.EAsync IO.Error (Task.Task (Except IO.Error Unit)))
    : IO (Carriers cap × Except IO.Error Unit × Drain.Report) := do
  if p == 0 then throw (.userError serveGroupZeroCarriersMessage)
  if p > e.workerCount then
    throw (.userError (serveGroupCarriersExceedWorkersMessage p e.workerCount))
  let start ← GroupStart.new
  let group ← GroupListeners.new
  let drain ← Drain.new
  let admission ← GroupAdmission.new count?
  if count? == some 0 then Drain.stopAccepting drain
  let launch := mkLaunch group drain
  let reportCell ← Std.Mutex.new (none : Option Drain.Report)
  -- Each bootstrap's completion updates this counter on that bootstrap's own carrier, so it is a locked cell
  -- rather than an `IO.Ref`: a lost decrement would leave no completion resolving the group's result, and the
  -- caller would wait for a result that cannot arrive.
  let doneLeft ← Std.Mutex.new p
  let result ← (Task.Join.new : IO (Task.Join (Except IO.Error Unit)))
  for worker in List.range p do
    let a : Task.EAsync IO.Error Unit :=
      groupBootstrap e p worker addr forceHandoff announce launch start group admission drain reportCell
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
    let outcome ← Task.EAsync.ofAsync
      (Task.Async.await (show Task.Task (Except IO.Error Unit) from ⟨result, cancel⟩))
    let report ← Task.EAsync.ofAsync (Drain.close drain .settle)
    monadLift (recordGroupReport reportCell report)
    match outcome with
    | .ok () => pure ()
    | .error err => throw err
  -- The carriers this route starts retire the whole listener group from their own threads as they leave, before
  -- each loop context is released. A raw exception ends a carrier's shift before any group callback runs, so this
  -- is what closes the source and every sibling listener on that path: the leaving carrier still owns its loop,
  -- and `abortAccepts` reaches each member's parked accept through that member's own lane. That resume may
  -- enqueue onto a cell the owner has already destroyed; the tombstone absorbs it by drop.
  let c ← startCarriersFromOnExit e 0 p (fun worker =>
    LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId ((e.workerId worker).index) do
      Drain.stopAccepting drain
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
  let report ← match ← reportCell.atomically do pure (← get) with
    | some report => pure report
    | none =>
        pure { kind := .closed, accepted := 0, settled := 0,
               cancelRequested := 0, cancelFailures := 0 }
  match abortError? with
  | some abortError => throw abortError
  | none => return (c, outcome, report)

/-- **Serve one listener per carrier for the explicit group route, pinned by default.** Worker `0` binds the
first listener on its own loop and publishes the address; every other worker joins on its own loop after that
single bind, so fanout happens here rather than in `Listener.bind`. With `count? = some n` the acceptors share
one counter. When it reaches zero, every sibling's parked accept is aborted and each loop closes its own listener.
Both group routes return the first handler's typed `IO.Error`, and the unbounded form stops accepting after that error.
Both close through `LeanIn.Runtime.Drain` with `Policy.settle`: each listener closes after its accept loop stops, then every paired body handle is awaited to its actual terminal (after connection close and counted cleanup) and its ticket settles once before route release; a connection refused by the count or a stopped admission is closed with no body. `serveGroupCarriersWithReport` returns the same pair plus the counted `Drain.Report`.
`forceHandoff` selects the single-acceptor
fallback for a test or a platform without TCP SO_REUSEPORT; otherwise the first bind attempts an owned SO_REUSEPORT
listener. If the platform or kernel refuses reuseport, worker 0 owns the only listener and dispatches accepted sockets
to the other workers' loops. That fallback duplicates a POSIX descriptor per accepted socket, so it is not a Windows
route; Windows is unsupported (`scidonia/leanin#60`).

A connection belongs to the loop that accepted it. The accept loop's own continuation and every body's first
step are enqueued on that loop's owner-only pinned lane, named by the bootstrap's explicit worker index, and the
connection's delivery route is that same lane, installed before its body starts; so the accept chain, the first
step and every later completion stay on the accepting carrier, and a foreign delivery wakes that loop natively
after enqueueing, while an owner-made raw delivery runs on the loop thread and takes the lane alone without a
native wake. The bootstrap tasks are placed in each worker's own LIFO slot before the carriers start, so
the owner that binds a loop is fixed by placement rather than by a wake that cannot target it.

The handler is the route's `Pinned Unit` body over a `PinnedConn`. A typed handler failure travels through the
pinned effect's error. Any failure from `waitCarriers` is returned in the existing inner `.error` instead of
being thrown by this route; this includes raw carrier exit, `c.stop` failure, and a carrier that leaves without a
result. The returned error may come from cleanup or teardown rather than the original failure. On raw carrier
exit, the route aborts accepts and closes the group's listeners before that carrier's loop is released. Direct
`runCarriersWait`, `Carriers.join`, and `c.stop` calls remain throwing; startup/preflight failures remain outer
IO exceptions. Calling `serveGroupCarriers` on an executor with pre-existing carriers remains unsupported. **Entry-form classification:** plain-run-safe — each of the `p` carriers owns and registers its own carrier loop, and accepted connections stay on the accepting carrier's loop and pinned lane; see `docs/interface.md` §8.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def serveGroupCarriers (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Carriers cap × Except IO.Error Unit) := do
  let (carriers, outcome, _) ←
    serveGroupWith e p addr count? forceHandoff announce (groupLaunchedPinned e body)
  return (carriers, outcome)

/-- The pinned group route with its terminal drain report beside the existing pair. Same parameters as
`serveGroupCarriers`, and the same `Policy.settle` closure and body-terminal settlement after counted cleanup; the
returned third component is the `LeanIn.Runtime.Drain.Report` for this group episode (`kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`; `.closed` with `settled = accepted` on normal shutdown).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def serveGroupCarriersWithReport (e : Executor cap) (_hooks : Hooks) (p : Nat)
    (addr : Std.Net.SocketAddress) (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) :
    IO (Carriers cap × Except IO.Error Unit × LeanIn.Runtime.Drain.Report) :=
  serveGroupWith e p addr count? forceHandoff announce (groupLaunchedPinned e body)

/-- **The shared counterpart of `serveGroupCarriers`.** The same carrier-local accept loops and startup
protocol; each accepted connection's handler is spawned on the shared inject instead of being pinned to the
accepting worker, and no delivery route is installed. It carries the same `Drain` (`Policy.settle`) closure and report route as the pinned route. Any failure from `waitCarriers` is returned in the
existing inner `.error` instead of being thrown; this includes raw carrier exit, `c.stop` failure, and a carrier
that leaves without a result. The returned error may come from cleanup or teardown rather than the original
failure. On raw carrier exit, the group aborts accepts and closes its listeners before that carrier's loop is
released. Direct `runCarriersWait`, `Carriers.join`, and `c.stop` calls remain throwing; startup/preflight
failures remain outer IO exceptions. Serving with pre-existing carriers remains unsupported. **Entry-form classification:** plain-run-safe — each of the `p` carriers owns and registers its own carrier loop while handlers run on the shared inject rather than a pinned lane; see `docs/interface.md` §8.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def serveGroupCarriersShared (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Shared (Except IO.Error Unit)) : IO (Carriers cap × Except IO.Error Unit) := do
  let (carriers, outcome, _) ←
    serveGroupWith e p addr count? forceHandoff announce (groupLaunchedShared e body)
  return (carriers, outcome)

/-- The shared group route with its terminal drain report beside the existing pair. Same parameters as
`serveGroupCarriersShared`, and the same `Policy.settle` closure and body-terminal settlement after counted cleanup; the
returned third component is the `LeanIn.Runtime.Drain.Report` for this group episode (`kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`; `.closed` with `settled = accepted` on normal shutdown).
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def serveGroupCarriersSharedWithReport (e : Executor cap) (_hooks : Hooks) (p : Nat)
    (addr : Std.Net.SocketAddress) (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Shared (Except IO.Error Unit)) :
    IO (Carriers cap × Except IO.Error Unit × LeanIn.Runtime.Drain.Report) :=
  serveGroupWith e p addr count? forceHandoff announce (groupLaunchedShared e body)

/-! ## The caller-owned serve route

`serveShared` is the same serving shape as `serveGroupCarriersShared`, on a loop the caller already owns instead
of loops the route creates. It binds on that loop, accepts on it and launches each admitted handler body with
`Spawn.spawnCallerLane`, on worker `0`'s pinned lane with `callerRootPush` as its shared route, so the accepted
connection's completion follows that lane too; the group-shared route keeps its independent launch on the shared
inject, while the pinned group route installs its accepting carrier's delivery before the body's first step.
Each admitted body's own completion is settled to that lane through a private one-shot registration with the
serving owner's `OwnerStop` capability, not through the launch handle's generic delivery, so a close that has
published admission still hands the serving program a terminal instead of dropping the delivery. The loop's
lifetime, its registration and its driver are the caller's, through `Runtime.withCarrierLoop` and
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

/-- The serving program's continuation on one body slot: the context of its awaiting step, and the continuation
the settling owner-lane item runs with that context re-bound at the lane's own index. -/
private structure ServeBodyWaiter where
  /-- The context of the serving program's awaiting step. -/
  ctx : Task.Ctx
  /-- The continuation, run on the owner lane that settles the slot. -/
  run : Except IO.Error Unit → Task.Ctx → IO Unit

/-- The guarded state of one body slot: the body's actual outcome once it arrived, the serving program's
continuations while it has not, and the close's own mark. Named so the `Mutex.atomically` blocks state their
state type rather than leaving `MonadStateOf`'s semi-out-parameter to instance search. -/
private structure ServeBodyState where
  /-- The body's actual outcome, once its terminal reached the slot. -/
  outcome : Option (Except IO.Error Unit) := none
  /-- The serving program's continuations registered before the outcome arrived. -/
  waiters : List ServeBodyWaiter := []
  /-- The close's own mark: the stop section took this body's registration and placed the stop item. -/
  stopped : Bool := false

/-- **One admitted body's private settlement slot.** The state is the body's actual outcome, the serving
program's continuations while it has not arrived, and the close's own mark. One mutex covers all three, so the
serving program's check-then-register and the settling item cannot both decide the slot is empty: either the
outcome is already there and the serving program continues in its own step, or the continuation is registered
and the item runs it on the serving owner's lane. The slot is the worker-`0` cell the private waiter publishes
into; it is not a task handle and has no generic delivery route behind it. -/
private structure ServeBodySlot where
  /-- The body's outcome, the continuations registered before it arrived, and the close's mark. -/
  state : Std.Mutex ServeBodyState

/-- An empty slot: no outcome, no waiter, no close mark. -/
private def ServeBodySlot.new : IO ServeBodySlot :=
  return ⟨← Std.Mutex.new ({} : ServeBodyState)⟩

/-- **The close's mark on one body slot.** It records that the stop section won this body's registration and
placed its stop item; it settles nothing and runs no continuation, so the serving drain keeps waiting for the
body's actual terminal. -/
private def ServeBodySlot.markStopped (slot : ServeBodySlot) : IO Unit :=
  slot.state.atomically do
    let s ← (get : Std.AtomicT ServeBodyState IO ServeBodyState)
    set ({ s with stopped := true } : ServeBodyState)

/-- **Publish one body outcome and run the serving waiter, if one is registered.** The outcome item is the only
caller — the accepted `OwnerStop.commit`'s lane item, or the executor's owner poll when the close took the
registration and the commit was refused — and the close's own stop item settles nothing, so one-shot
arbitration has already happened: a second publication is an invariant failure rather than a race to tolerate.
The waiters are taken under the slot's lock and run after it is released — running a continuation while holding
the slot would make the next body's check a re-entrant wait on the same lock. -/
private def ServeBodySlot.settle (slot : ServeBodySlot) (i : Nat) (r : Except IO.Error Unit) : IO Unit := do
  let (published, waiters) ← slot.state.atomically do
    -- The state type is stated on `get`: `MonadStateOf`'s state parameter is a semi-out-parameter, which a
    -- pattern bind does not propagate an expected type to.
    let s ← (get : Std.AtomicT ServeBodyState IO ServeBodyState)
    if s.outcome.isSome then
      return (false, ([] : List ServeBodyWaiter))
    else
      set ({ s with outcome := some r, waiters := [] } : ServeBodyState)
      return (true, s.waiters)
  unless published do
    throw (.userError serveSharedSettledTwiceMessage)
  for w in waiters do
    w.run r (w.ctx.rebind i)

/-- **Register the serving program's continuation, or continue now when the body already settled.** The check
and the registration are one critical section, so an outcome that lands between a caller's own read and this
call is seen here instead of missed. A settled slot runs the continuation in the current step, which is the
case this exists for: a body may finish before the serving program reaches its drain. The close's mark does not
enter this decision: it neither settles the slot nor releases a registered continuation. -/
private def ServeBodySlot.onReady (slot : ServeBodySlot) (ctx : Task.Ctx)
    (k : Except IO.Error Unit → Task.Ctx → IO Unit) : IO Unit := do
  let settled? ← slot.state.atomically do
    let s ← (get : Std.AtomicT ServeBodyState IO ServeBodyState)
    match s.outcome with
    | some r => return some r
    | none   =>
        set ({ s with waiters := (⟨ctx, k⟩ : ServeBodyWaiter) :: s.waiters } : ServeBodyState)
        return none
  match settled? with
  | some r => k r ctx
  | none   => pure ()

/-- One body outcome awaited on the serving program's step: already settled continues in this step, otherwise
the slot's registered continuation is run by the item that settles it. -/
private def awaitServeBody (slot : ServeBodySlot) : Task.Async (Except IO.Error Unit) :=
  ⟨fun k ctx => slot.onReady ctx k⟩

/-- Drain every admitted body's slot, reporting the first failure the outcomes carry. Every slot is awaited,
so the return still means every admitted body reached its settlement; the reported error is the first one found
in the list's order, which is the one `joinAllFirstError` would report for the same registry. -/
private def drainServeBodies (bodies : List ServeBodySlot) : Task.EAsync IO.Error (Option IO.Error) :=
  bodies.foldlM (fun first slot => do
    match ← Task.EAsync.ofAsync (awaitServeBody slot) with
    | .ok _ => pure first
    | .error bodyError => pure (if first.isNone then some bodyError else first))
    (none : Option IO.Error)

/-- **Commit one served body's outcome through the serving owner's one-shot registration.** The retirement and
the lane placement are `OwnerStop.commit`'s one transition: while the close is unpublished the registration is
retired and the outcome item is queued on worker `0`'s lane, where it publishes the slot and runs the serving
waiter. The commit's origin is the firing identity's: a positive `Ctx.matchesCurrentOwnerStop` match for the
route capability selects the owner's no-wake spelling, while a definite mismatch, a firing thread that is not the
route capability's registered lane (another lane's, or none at all), or no identity at all selects the foreign
spelling, whose accepted publication runs the executor's installed owner wake. The optional settlement
capability is never consulted for the origin.

Once the close has published, the commit is refused: the stop section placed its own stop item instead, and that
item only marks the slot. The body's actual terminal still has to reach the serving program, so the refused
branch offers the outcome item to the executor's owner poll under this serving session's key — the live-key test
and the append are one section, so a completion whose session already retired appends nothing, while the owner's
own take fires what a live key accepted before the drain returns. Nothing runs a continuation on the delivering
thread. -/
private def serveBodyCommit (e : Executor cap) (session : Nat) (cap : Sched.Executor.OwnerStop Task.Item)
    (ctx : Task.Ctx) (id : Nat) (slot : ServeBodySlot) (r : Except IO.Error Unit) : BaseIO Unit := do
  let item : Task.Item := Task.Item.ofIndexed none (fun i => slot.settle i r)
  let laneOwned ← Task.Ctx.matchesCurrentOwnerStop ctx cap
  let ownerOrigin : Bool :=
    match laneOwned with
    | some true => true
    | _         => false

  let admission ←
    if ownerOrigin then Sched.Executor.OwnerStop.commitOwner cap id item
    else Sched.Executor.OwnerStop.commit cap id item
  match admission with
  | .accepted => pure ()
  | .refused  => Sched.Executor.offerOwnerItem e session item

/-- **A served body whose outcome is committed through the private waiter.** The body's own `Except` value is
committed before the launch's handle is settled, so it reaches the serving program through the one registration
the close arbitrates rather than through the handle's generic delivery. The firing context `ctx'` is passed on:
it is the only origin evidence the commit has, and it is never inferred from the settlement capability. The
handle's cell is still resolved (the launch's own completion), but nothing awaits it: no queue push stands
between a body's outcome and the serving program.

**Error ordering and source.** `callbackStarted` separates the two failure sources. A raw `IO.Error` thrown by
the body's `a.step` *before* it invokes this wrapper's callback is the body's own terminal refusal (for example
the serving wrapper's close refusal): the slot would otherwise have no terminal and the serving drain would
wait forever, so the error is committed to the slot as `.error err` and the launch is settled with the same
value. An exception thrown *after* the callback started — from the commit path or the launch continuation —
is a defect of the settlement, not a body terminal; it is rethrown unchanged and never overwrites or duplicates
the slot's outcome. The commit therefore always precedes the launch settlement on both paths. -/
private def serveSharedBodyLaunched (e : Executor cap) (session : Nat)
    (cap : Sched.Executor.OwnerStop Task.Item) (id : Nat)
    (slot : ServeBodySlot) (a : Task.Async (Except IO.Error Unit)) :
    Task.Async (Except IO.Error Unit) :=
  ⟨fun k ctx => do
    let callbackStarted ← IO.mkRef false
    try
      a.step (fun r ctx' => do
        callbackStarted.set true
        serveBodyCommit e session cap ctx' id slot r
        k r ctx') ctx
    catch err =>
      if ← callbackStarted.get then
        -- Post-callback: the body already handed its terminal to the commit path; this failure belongs to that
        -- path, so it rethrows unchanged and the slot is not touched again.
        throw err
      else
        -- Pre-callback: the body threw before producing a terminal. Commit that actual error so the accepted
        -- slot always reaches one, then settle the launch with the same value rather than letting the raw
        -- exception escape the carrier.
        serveBodyCommit e session cap ctx id slot (.error err)
        k (.error err) ctx⟩

/-- The refusal an accept step records when the serving owner's close has already taken its settlements: the
just-accepted connection has no body that could be settled, so the step retires it instead of launching
one. -/
private def serveBodyUnregisteredError : IO.Error :=
  .userError serveSharedUnregisteredMessage

/-- Retire a just-accepted connection that no serving body owns: close it, append a refused close to the
refusal that stopped accepting, record the result as the group's terminal error, and stop every listener's
accept side. A close the shim refuses is context after the refusal, and a refused accept stop is appended as
context by `serveSharedProgram`'s selection; neither replaces the refusal. -/
private def serveSharedRefusedConn (e : Executor cap) (group : GroupListeners) (c : Conn)
    (refusal : IO.Error) : Task.EAsync IO.Error Unit := do
  let closeFailure? : Option IO.Error ←
    monadLift (show IO (Option IO.Error) from
      try
        Io.close c
        pure none
      catch closeError => pure (some closeError))
  let recorded : IO.Error :=
    match closeFailure? with
    | none => refusal
    | some closeError =>
        .userError s!"{refusal}; closing the accepted connection also failed: {closeError}"
  monadLift (group.recordTerminalError recorded)
  monadLift (group.abortAccepts e none)

/-- The serving core's outcome: an ordinary finished serve, or a pinned caller-owned serve whose accept loop
retired a connection after worker `0`'s lane closed admission. -/
private inductive ServeOutcome where
  | served
  | closedAdmission

/-- Retire a just-accepted connection whose pinned route found admission closed after stop: close it with no
body, mark the closed-admission outcome, and stop every listener's accept side. A close the shim refuses is
recorded as the terminal error so it is not lost; a refused accept stop remains the group's abort error. -/
private def servePinnedClosedConn (e : Executor cap) (group : GroupListeners) (c : Conn) :
    Task.EAsync IO.Error Unit := do
  let closeFailure? : Option IO.Error ←
    monadLift (show IO (Option IO.Error) from
      try
        Io.close c
        pure none
      catch closeError => pure (some closeError))
  match closeFailure? with
  | none => monadLift (group.recordClosedAdmission)
  | some closeError => monadLift (group.recordTerminalError closeError)
  monadLift (group.abortAccepts e none)

/-- The accept loop `serveShared` drives on the caller's loop. `count? = some n` stops after `n` admissions; the
unbounded form stops only when the accept side does, which a handler failure or an accept failure causes. A
stopped accept is a deliberate end and is not the call's failure; any other accept failure is recorded on the
group and stops accepting, so the caller learns it from the result instead of a thrown step.

Each accepted connection gets a private body slot before its body can be visible: the close's settlement is
registered with the serving owner's `OwnerStop` capability first, then the body is launched with
`Spawn.spawnCallerLane` on worker `0`'s pinned lane and wrapped so its own `Except` outcome commits through that
registration — never through the launch handle's generic delivery. The group's shared failure report still
wraps the handler, so the first handler failure stops accepting before `Conn.serveBody` closes that connection.
A registration the close has already taken, or a launch the lane refuses, leaves no body to settle the
connection: the loop closes that just-accepted `Conn` itself, retires a registration the launch never used,
records the refusal as the group's terminal error, stops every listener's accept side, and ends with the slots
it already holds. A close the shim refuses is reported as context after the refusal, which stays the primary
failure.

The returned list is the admitted bodies' slots, newest first, for the program's private drain. A body may finish
before the program joins it: its slot holds the outcome, so the drain reads it from there instead of losing it,
and a body that finishes after the close publishes reaches it through the owner poll under this serving
session's key. -/
private partial def serveAcceptLoop (e : Executor cap) (hooks : Hooks) (l : Listener)
    (count? : Option Nat) (served : Nat) (group : GroupListeners)
    (pinnedAdmission : Bool)
    (launch : Conn → Nat → ServeBodySlot → Task.Ctx → Task.EAsync IO.Error (Except IO.Error Unit))
    (cap : Sched.Executor.OwnerStop Task.Item) (session : Nat)
    (bodies : List ServeBodySlot) : Task.EAsync IO.Error (List ServeBodySlot) := do
  let finished : Bool := match count? with
    | none => false
    | some n => served >= n
  if finished then
    pure bodies
  else
    let accepted : Except IO.Error Conn ←
      try
        pure (.ok (← Listener.accept l hooks))
      catch acceptError => pure (.error acceptError)
    match accepted with
    | .error acceptError =>
        if ← monadLift (Io.Listener.acceptWasStopped l) then
          pure bodies
        else
          monadLift (group.recordTerminalError acceptError)
          monadLift (group.abortAccepts e none)
          pure bodies
    | .ok c =>
        let stoppingNow ←
          (if pinnedAdmission then (monadLift (e.isStopping) : Task.EAsync IO.Error Bool)
           else pure false)
        if stoppingNow then
          -- Worker `0`'s lane has closed admission: retire the accepted connection with no body and let the
          -- pinned route report the typed stopped-lane refusal after draining the bodies already admitted.
          servePinnedClosedConn e group c
          pure bodies
        else
          let slot ← (monadLift ServeBodySlot.new : Task.EAsync IO.Error ServeBodySlot)
          -- The registered item is the close's own mark: `stop` places it on the owner's lane in the section that
          -- publishes the close, and firing it only records the stop. It must not settle the slot or release the
          -- serving drain — the body's actual terminal still arrives through the commit, or through the owner
          -- poll once the commit is refused.
          let closed : Task.Item :=
            Task.Item.ofIndexed none (fun _ => slot.markStopped)
          let registration ←
            (monadLift (Sched.Executor.OwnerStop.register cap closed) :
              Task.EAsync IO.Error (Option Nat))
          match registration with
          | none =>
              -- The close already took its registrations, so no body could be settled: retire the connection
              -- rather than launch a body whose completion has no terminal.
              if pinnedAdmission then
                servePinnedClosedConn e group c
              else
                serveSharedRefusedConn e group c serveBodyUnregisteredError
              pure bodies
          | some id =>
              let stoppedAfter ←
                (if pinnedAdmission then (monadLift (e.isStopping) : Task.EAsync IO.Error Bool)
                 else pure false)
              if stoppedAfter then
                -- A registration from an admitted working lane is retained after the close; the pinned route
                -- still refuses a body for a connection accepted after stop, so retire it with no launch.
                monadLift (Sched.Executor.OwnerStop.cancel cap id)
                servePinnedClosedConn e group c
                pure bodies
              else
                let stepCtx : Task.Ctx ←
                  (show Task.EAsync IO.Error Task.Ctx from ⟨fun k ctx => k (.ok ctx) ctx⟩)
                let launched : Except IO.Error Unit ← launch c id slot stepCtx
                match launched with
                | .ok () =>
                    serveAcceptLoop e hooks l count? (served + 1) group pinnedAdmission launch cap session
                      (slot :: bodies)
                | .error spawnError =>
                    serveSharedRefusedConn e group c spawnError
                    pure bodies

/-- The caller-owned serving program shared by `serveShared`, `serveSingleOwner` and `servePinned`: admit
connections, drain every admitted body's private slot, and close the listener it was given through the route's
single close attempt. The outcome carries the group's recorded handler, accept or launch failure first — a
refused root or accepted connection is the terminal that started the cleanup — with any refused accept-stop
appended as context, then a drained body's own error. An abort failure therefore cannot replace the terminal
that caused it. A pinned route whose accept loop retired a connection after closed admission reports
`.closedAdmission` when no recorded terminal or abort failure took precedence; a drained body error alone does
not displace it. The close is attempted before that
result is selected, so the driver's final loop pass applies it, and its failure is captured rather than thrown:
a serving failure already observed stays the result, with the close failure appended to it, and the close
failure is the result only when none was observed. -/
private def serveProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (closeAttempt : IO.Ref Bool) (count? : Option Nat)
    (pinnedAdmission : Bool)
    (mkLaunch : GroupListeners → Sched.Executor.OwnerStop Task.Item → Nat →
      Conn → Nat → ServeBodySlot → Task.Ctx → Task.EAsync IO.Error (Except IO.Error Unit))
    (session? : Option Nat)
    : Task.EAsync IO.Error ServeOutcome := do
  let group ← monadLift (GroupListeners.new : IO GroupListeners)
  monadLift (group.add l)
  -- The serving owner's lane is worker `0`'s, the lane the calling driver drains; every admitted body's
  -- settlement is registered under this capability before its first step.
  let cap := e.ownerStop (e.workerId 0)
  -- The session opens before the accept loop, so a post-stop body outcome offered while the loop is still
  -- accepting finds an owner that is polling; it closes after the drain, which is what lets a stop drain leave.
  -- A caller-owned pinned route opens it before its root is admitted and supplies the same key here so the
  -- root's shared route and the body commits share one owner-poll session.
  let session ←
    (match session? with
      | some s => pure s
      | none => (monadLift (Sched.Executor.beginOwnerPoll e) : Task.EAsync IO.Error Nat))
  let launch := mkLaunch group cap session
  let bodyError? ←
    try
      let bodies ← serveAcceptLoop e hooks l count? 0 group pinnedAdmission launch cap session []
      let bodyError? ← drainServeBodies bodies
      closeOwnerPollSession e session
      pure bodyError?
    catch err =>
      closeOwnerPollSession e session
      throw err
  let abortError? : Option IO.Error ← monadLift group.abortError?
  let terminalError? : Option IO.Error ← monadLift group.terminalError?
  let closedAdmission ← monadLift group.closedAdmission?
  -- A close can queue part of its work and then fail; capturing the failure keeps it from ending the computation
  -- before the serving result it must not replace has been selected.
  let closeFailure? : Option IO.Error ←
    monadLift (show IO (Option IO.Error) from
      try
        closeListenerOnce closeAttempt l
        pure none
      catch closeError => pure (some closeError))
  let recordedError? : Option IO.Error :=
    -- The recorded terminal is primary: it is the refusal or failure that started the cleanup. A refused
    -- accept stop is cleanup context appended after it, never a replacement.
    match terminalError?, abortError? with
    | some terminalError, some abortError =>
        some (.userError s!"{terminalError}; stopping the listeners also failed: {abortError}")
    | some terminalError, none => some terminalError
    | none, some abortError => some abortError
    | none, none => none
  match recordedError?, closeFailure? with
  | some servingError, some closeError =>
      throw (.userError s!"{servingError}; the listener close also failed: {closeError}")
  | some servingError, none => throw servingError
  | none, _ =>
      if closedAdmission then
        match closeFailure? with
        | some closeError => throw closeError
        | none => pure .closedAdmission
      else
        let servingError? : Option IO.Error :=
          match bodyError? with
          | some bodyError => some bodyError
          | none => none
        match servingError?, closeFailure? with
        | some servingError, some closeError =>
            throw (.userError s!"{servingError}; the listener close also failed: {closeError}")
        | some servingError, none => throw servingError
        | none, some closeError => throw closeError
        | none, none => pure .served

/-- **The ordinary `serveShared` body launch with the single-owner direct branch.** Its first step on worker
`0`'s pinned lane asks `Io.directViewPlan` to qualify the connection. On success it publishes the serving root
route on the accepted connection through `Conn.setDelivery` (the direct view shares that route cell), then runs
the handler against the direct view without `Conn.serveBody`'s close wrapper, with one first-wins terminal: a
typed failure already reached the group through `groupReportShared`, and a raw throw before the terminal records
the group failure and stops accepts; either then closes the connection through `Io.close` (a close refusal
becomes the outcome), commits through `serveBodyCommit`, and settles the launch once. A throw after the terminal
is rethrown unchanged. On `none` the launch delegates unchanged to `serveSharedBodyLaunched` and
`serveSharedBody`, whose route publication and close lifetime stay as they were. -/
private def serveSharedBodyDispatched (e : Executor cap) (session : Nat)
    (cap : Sched.Executor.OwnerStop Task.Item) (id : Nat) (slot : ServeBodySlot)
    (group : GroupListeners) (body : Conn → Shared (Except IO.Error Unit))
    (c : Conn) : Task.Async (Except IO.Error Unit) :=
  ⟨fun k ctx => do
    let started ← Std.Mutex.new (false : Bool)
    let claim : IO Bool :=
      started.atomically do
        if ← get then return false
        set true
        return true
    let closeAndCommit (r : Except IO.Error Unit) : IO (Except IO.Error Unit) := do
      let outcome : Except IO.Error Unit ←
        try
          Io.close c
          pure r
        catch closeError => pure (.error closeError)
      serveBodyCommit e session cap ctx id slot outcome
      pure outcome
    let handleThrow : IO.Error → IO Unit := fun err => do
      let first ← claim
      if first then
        group.recordTerminalError err
        group.abortAccepts e none
        let outcome ← closeAndCommit (.error err)
        k outcome ctx
      else
        throw err
    let plan := Io.directViewPlan c handleThrow
    match ← plan.run with
    | none =>
        serveSharedBodyLaunched e session cap id slot
          (serveSharedBody (fun c' => groupReportShared e group none (body c')) c) |>.step k ctx
    | some direct =>
        let publish : IO (Option IO.Error) := do
          try
            Conn.setDelivery c ctx.resumeShared ctx.resumeShared
            pure none
          catch err => pure (some err)
        match ← publish with
        | some err => handleThrow err
        | none =>
            let directBody : Task.Async (Except IO.Error Unit) :=
              Shared.toAsync (groupReportShared e group none (body direct))
            try
              directBody.step (fun r _ctx' => do
                let first ← claim
                if first then
                  let outcome ← closeAndCommit r
                  k outcome ctx
                else
                  pure ()) ctx
            catch err =>
              handleThrow err⟩

/-- The shared route's body launch on worker `0`'s pinned lane, exactly as `serveShared` has always launched
it: a refused root cancels the settlement registration and reports the spawn refusal to the accept loop. -/
private def serveSharedLaunch (e : Executor cap) (session : Nat)
    (cap : Sched.Executor.OwnerStop Task.Item) (id : Nat) (slot : ServeBodySlot)
    (group : GroupListeners) (body : Conn → Shared (Except IO.Error Unit))
    (c : Conn) : IO (Except IO.Error Unit) := do
  try
    let _ ← Spawn.spawnCallerLaneOn e (some session)
      (serveSharedBodyDispatched e session cap id slot group body c)
    pure (.ok ())
  catch spawnError =>
    -- The root was refused, so no body will commit this registration: retire it here rather than leave a stop
    -- hook for a body that never started.
    Sched.Executor.OwnerStop.cancel cap id
    pure (.error spawnError)

/-- `serveShared`'s program on the caller's loop, built on the shared serving machinery. -/
private def serveSharedProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (closeAttempt : IO.Ref Bool)
    (count? : Option Nat) (body : Conn → Shared (Except IO.Error Unit)) : Task.EAsync IO.Error Unit := do
  let _ ← serveProgram e hooks l closeAttempt count? false
    (fun group cap session =>
      fun c id slot _stepCtx =>
        Task.EAsync.ofAsync (Task.Async.ofIO (serveSharedLaunch e session cap id slot group body c)))
    none
  pure ()

/-- One admitted single-owner body's settlement state: the shared private body slot and its serving owner
registration, the connection to close on exit, the group that records a failure before that close, and the
first-wins terminal mark. `started` is also the pre/post-terminal throw split: a raw throw while it is false is
the body's error terminal, while a throw after it is true is rethrown unchanged. -/
private structure SingleOwnerBody (cap : Nat) where
  e : Executor cap
  session : Nat
  stopCap : Sched.Executor.OwnerStop Task.Item
  ctx : Task.Ctx
  id : Nat
  slot : ServeBodySlot
  group : GroupListeners
  conn : Conn
  started : Std.Mutex Bool

/-- Claim the body's one terminal. The first completion or pre-terminal throw wins; a later completion or a
throw after the terminal leaves the mark set and takes the rethrow/ignore path. -/
private def SingleOwnerBody.claim {cap : Nat} (b : SingleOwnerBody cap) : IO Bool :=
  b.started.atomically do
    if ← get then return false
    set true
    return true

/-- The single-owner body's terminal sequence, run once: a failing body first records the group terminal error
and stops its listener's accept side (the same `groupReportFailure` order), then `Io.close` closes the
connection with the same close-on-exit precedence as `Conn.serve` (a close refusal is the body outcome), and the
resulting outcome is committed through the shared `serveBodyCommit`. The optional `afterClose` action runs
immediately after the close attempt and before `serveBodyCommit`; it defaults to no-op so existing
`serveSingleOwner` callers are unchanged, and rehomed bodies use it to schedule the target-owner close pump. -/
private def singleOwnerTerminal {cap : Nat} (b : SingleOwnerBody cap)
    (r : Except IO.Error Unit) (afterClose : IO Unit := pure ()) : IO Unit := do
  match r with
  | .error err =>
      b.group.recordTerminalError err
      b.group.abortAccepts b.e none
  | .ok () => pure ()
  let outcome : Except IO.Error Unit ←
    try
      Io.close b.conn
      pure r
    catch closeError => pure (.error closeError)
  afterClose
  serveBodyCommit b.e b.session b.stopCap b.ctx b.id b.slot outcome

/-- Launch one admitted single-owner body inline on the accept loop's step (on the loop owner thread). It asks
the internal `directViewPlan` thunk to compute qualification privately and returns a direct view only when it
qualifies (`none` keeps the ordinary connection with no refusal), hands the body a `CompletionOf` whose
`done`/`fail` invoke the terminal sequence once, and wraps both the initial body call and every direct callback
in the pre-terminal and post-terminal throw guard. The launch always answers `.ok ()` unless a post-terminal
throw is rethrown unchanged; the body's actual outcome travels through the shared `ServeBodySlot` commit. -/
private def serveSingleOwnerLaunch (e : Executor cap) (group : GroupListeners)
    (stopCap : Sched.Executor.OwnerStop Task.Item) (session : Nat) (id : Nat)
    (slot : ServeBodySlot)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit)
    (c : Conn) (stepCtx : Task.Ctx) : IO (Except IO.Error Unit) := do
  let started ← Std.Mutex.new (false : Bool)
  let b : SingleOwnerBody cap :=
    { e := e, session := session, stopCap := stopCap, ctx := stepCtx, id := id, slot := slot,
      group := group, conn := c, started := started }
  let handleThrow : IO.Error → IO Unit := fun err => do
    let first ← b.claim
    if first then
      singleOwnerTerminal b (.error err)
    else
      throw err
  let completion : LeanIn.Async.CompletionOf IO.Error Unit :=
    { done := fun () => do
        let first ← b.claim
        if first then singleOwnerTerminal b (.ok ()) else pure ()
      fail := fun err => do
        let first ← b.claim
        if first then singleOwnerTerminal b (.error err) else pure () }
  let plan := Io.directViewPlan c handleThrow
  let c' ← match ← plan.run with
    | some direct => pure direct
    | none => pure c
  try
    body c' completion
    pure (.ok ())
  catch err =>
    -- A raw throw before the terminal becomes the body's `.error` terminal through the same commit/close path;
    -- after the terminal it is rethrown unchanged. A failure of the terminal sequence itself propagates.
    handleThrow err
    pure (.ok ())

/-- `serveSingleOwner`'s program on the caller's loop: the same accept loop, private body slots, owner-poll
session, drain and close/result selection as `serveShared`, with the inline single-owner body launcher. -/
private def serveSingleOwnerProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (closeAttempt : IO.Ref Bool) (count? : Option Nat)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit) : Task.EAsync IO.Error Unit := do
  let _ ← serveProgram e hooks l closeAttempt count? false
    (fun group stopCap session =>
      fun c id slot stepCtx =>
        Task.EAsync.ofAsync
          (Task.Async.ofIO (serveSingleOwnerLaunch e group stopCap session id slot body c stepCtx)))
    none
  pure ()

/-- **Serve one listener on the caller's own carrier loop.** The caller creates, registers and owns `lp` through
`Runtime.withCarrierLoop`; this route binds `addr` on that same loop, announces the bound address and its route,
and accepts on it while `Runtime.runOn` drives the calling thread. It creates, registers, stops and frees no loop
and starts no carrier, so the loop outlives the call and a later operation on it stays the caller's to issue.

Each admitted connection's body is the shared effect, launched with `Spawn.spawnCallerLane`: its first step is placed on
worker `0`'s pinned lane and `callerRootPush` is its shared-route verb, so the body's continuations and the
accepted connection's published completion route stay on the lane `Runtime.runOn` drains on the calling thread.
The group-shared route keeps its own launch on the shared inject and the pinned group route installs its
accepting carrier's lane; this route's bodies and their `Conn` completion are on the caller's lane instead.
The connection is closed when the body is done with it, by `Conn.serveBody`'s lifetime rule.

Each admitted body is settled through its own private slot rather than through the `Spawn.spawnCallerLane` handle. A
stop item is registered under worker `0`'s `OwnerStop` capability before the root is pushed, so a body that
finishes first finds its registration live and a close that arrives first places that stop item; the item only
marks the slot and never releases the drain. The body's `Except` outcome is then committed through the same
registration in one transition that retires it and queues the outcome item on the serving owner's lane, whose
origin is the firing identity: a same-owner completion takes the no-wake owner commit and a foreign one takes
the commit whose publication runs the carrier-loop wake. When the close has already published the commit is
refused and the outcome is offered to the executor's owner poll instead, which the serving owner fires before
the drain returns. Exactly one outcome reaches the slot, and the serving program reads it from there (a body
may have settled before the program joined it) or is resumed by that item. Nothing awaits the launch handle, so
no generic `Join` delivery stands between a body's outcome and the serving program, and the drain waits for the
body's actual terminal rather than for its own stop mark. A member's own deliveries are not dropped behind that
stop either, by one of two rules. The **session fallback** does not check the producer's lane: the body is
launched with this session's key, so worker `0`'s lane refusing its completion offers the item to the session's
sink (`callerRootPush`), and the owner drain fires it because the route opened a live session before the body
could park. The **admitted-lane** rule is the executor's: an awaited connection operation whose registration or
commit arrives from a step on one of this executor's lanes is retained or accepted after the close (the
admitted-lane check) and settled when the loop the driver is still pumping delivers it. Every other post-close
delivery is refused with nothing appended: a completion that reaches the executor from a thread on none of its
lanes, a commit whose registration the close already took, or one that belongs to a chain no serving session
launched. A user-supplied body whose await must survive *that* has to settle through an owner-settled/value-slot
route (`OwnerStop`, the typed admission sidecar, or the private body slot above), not through generic `Join`;
generic `Join` itself is unchanged.

A raw `IO.Error` the body's own step throws before it produces its terminal — for example the serving
wrapper's close refusal — is committed to the body's private slot as that body's `.error`, so the drain still
observes exactly one terminal for an accepted body. An exception from the settlement path itself, after the
body handed its terminal to the commit, is rethrown unchanged and never overwrites or duplicates the slot.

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

A refused `Spawn.spawnCallerLane` launch leaves no body to own the accepted connection: the loop retires that launch's
newly registered settlement, closes the connection and records the refusal, so the connection is retired rather
than abandoned and no stop hook outlives the body that never started. A registration the close has already taken
is the same case one step earlier: no body is launched, the connection is closed, and the refusal is recorded.

`count? = some n` admits up to `n` connections and returns once it has admitted `n` or a failure stopped
accepting. `count? = none` keeps accepting until a handler failure or an accept failure stops it. Both forms then
drain every admitted body's private slot and report the first failure in this order: the first recorded handler,
accept, launch or refused-root failure, with a refused accept stop appended as context after it, then a drained
body's own error. A close that published
before a body settled does not turn that body into a closed result: its stop item only marks the slot, and its
actual terminal is published through the executor's owner poll, so the drain waits for it and reports whatever
failure it carries. After that drain the serving program attempts the listener's close, and a close failure
never replaces a serving failure the call already observed:
with both, the serving failure is the error and the close failure is appended as context; with no serving
failure, the close failure is the error. Startup — the bind, the address and route queries, and
`announce` — is an IO exception, as it is for the group routes. Any failure after the bind — a query or `announce`
exception, or an exception thrown by `runOn`'s driver — best-effort rolls the bound listener back: the call
attempts the listener's close at most once, in the serving program or in this rollback, and pumps the caller's
loop twice so the queued close work is applied. The call raises the original exception unchanged; when the
rollback itself fails, the raised exception carries the original failure first and the cleanup failure after it.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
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

/-- **Serve one listener on the caller's own carrier loop with a single-owner direct connection path.** The
calling shape matches `Runtime.serveShared`: the caller owns `lp` through `Runtime.withCarrierLoop`, this route
checks `Io.ownsCarrierLoop`, binds `addr` on that loop, announces the bound address and route, and accepts on it
while `Runtime.runOn lp e` drives the calling thread. It creates, registers, stops and frees no loop and starts no
carrier. Startup and `announce` failures are IO exceptions with the same at-most-once listener close and
post-bind rollback as `serveShared`; after bind, the result/error precedence is `serveShared`'s: the first
handler/accept failure is primary, a refused accept stop is appended context, then a drained body error, and a
listener close failure is appended to a serving failure or is the error when serving succeeded.

Each admitted connection gets the same private `ServeBodySlot`, stop-mark registration and owner-poll session
accounting as `serveShared`, but its body is `body c' completion` — an `IO` action taking a `Conn` and a
`LeanIn.Async.CompletionOf IO.Error Unit` whose `done`/`fail` invoke the body's terminal once. The body's initial
call runs inline on the accept loop's owner-thread step (no per-body `Spawn.spawnCallerLaneOn` launch); its direct
raw callbacks run inline on that same loop owner thread. The body's terminal sequence runs once: a failing body
first records the group terminal error and stops its listener's accept side, then `Io.close` closes the connection
with `Conn.serve`'s close-on-exit precedence, and the resulting outcome commits through `serveBodyCommit`. A body
that never invokes `completion` stays unsettled like a parked `serveShared` body; a raw `IO.Error` thrown before
the terminal becomes the body's `.error` terminal, and one thrown after the terminal is rethrown unchanged.

**Supported direct shape and limits.** The connection is a direct view of the accepted `Conn` when it was accepted
on a carrier-owned context, is not pinned and has no owner lane, its delivery route cell is empty, and it belongs
to the calling thread's current loop and that loop is not stopping (this route binds only the ordinary exclusive
listener `Listener.bind` creates). On that view, `recvRaw`, `recvStallRaw`, `sendRaw` and `sendAllRaw` called on the
owning loop thread take the owner-only native direct slot table (no general ticket, raw registry, `Task`/`Join`,
delivery route or `OwnerStop` per operation); `recvStallRaw` deadlines are swept by the loop owner with the loop's
own wheel clock. Every other shape falls back to the unchanged general path: default context,
`serveShared`/group/pinned connections, cross-thread calls, an already-occupied same-direction direct slot, the
withdrawable/timeout/control raw forms, awaited `Conn.recv`/`send`/`sendAll`/`shutdown`/`closeWait`, and
`sleepRaw`/`acceptRaw`. A `Conn` obtained from this route refuses `Conn.setDelivery` before installing a route.
`Io.CarrierLoop.directOpCounts` reports direct registrations and fallbacks for the loop. `closeRaw` is already
synchronous and unchanged. Per-connection accept, `ServeBodySlot`, `OwnerStop` registration/commit and the accept
loop itself remain on the general accounting path; this route does not promise a timing or throughput bound.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def serveSingleOwner (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit) :
    IO (Except IO.Error Unit) := do
  unless ← Io.ownsCarrierLoop do
    throw (.userError
      "Runtime.serveSingleOwner: the calling thread owns no carrier loop; serve on the loop Runtime.withCarrierLoop provides")
  let l ← Listener.bind addr
  let closeAttempt ← newServeCloseAttempt
  try
    let boundAddr ← Listener.sockName l
    let route ← Listener.routeOf l
    announce boundAddr route
    runOn lp e (serveSingleOwnerProgram e hooks l closeAttempt count? body)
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

/-- **The typed reasons a caller-owned pinned serve call refuses.** A pure refusal so a caller branches on the
constructor rather than matching error strings: `.nonOwner` when `lp` has no owner or is owned by another
thread, `.unregisteredThread` when the calling thread owns `lp` but has not registered a carrier loop for
itself, and `.stoppedLane` when the supplied executor is stopping or worker `0`'s pinned lane refused
admission. -/
inductive PinnedServeRefusal where
  /-- The supplied carrier loop is not owned by the calling thread. -/
  | nonOwner
  /-- The calling thread owns the loop but has no registered carrier loop. -/
  | unregisteredThread
  /-- The supplied executor is stopping or its worker `0` lane closed admission. -/
  | stoppedLane
deriving Inhabited, BEq, Repr

/-- **The terminal outcome of a caller-owned pinned serve that did not finish cleanly.** `.refused` carries a
typed pre-start or closed-admission refusal; `.failed` carries an ordinary serving `IO.Error` with the same
precedence `Runtime.serveShared` reports. -/
inductive PinnedServeFailure where
  /-- A typed refusal: the loop, thread registration or lane admission did not admit the serve. -/
  | refused (refusal : PinnedServeRefusal)
  /-- A serving failure: an accept, install, handler, drain, stop or listener-close failure. -/
  | failed (cause : IO.Error)
deriving Inhabited

instance : Repr PinnedServeFailure where
  reprPrec value _ :=
    match value with
    | .refused refusal => Repr.reprPrec refusal 0
    | .failed cause => Repr.reprPrec (toString cause) 0

/-- **A served pinned body whose outcome commits through the private body slot.** The body's actual `Except`
terminal is committed before the launch handle is settled, so it reaches the serving drain through the one
owner-stop registration the close arbitrates. The shared first-wins mark is set before the commit so a raw
throw after the terminal is rethrown unchanged and never overwrites or duplicates the slot's outcome. -/
private def servePinnedBodyLaunched (e : Executor cap) (session : Nat)
    (cap : Sched.Executor.OwnerStop Task.Item) (id : Nat)
    (slot : ServeBodySlot) (terminalClaimed : Std.Mutex Bool)
    (a : Task.Async (Except IO.Error Unit)) : Task.Async (Except IO.Error Unit) :=
  ⟨fun k ctx => do
    a.step (fun r ctx' => do
      terminalClaimed.atomically do set true
      serveBodyCommit e session cap ctx' id slot r
      k r ctx') ctx⟩

/-- Launch one accepted connection's pinned body on the accepting worker's pinned lane. Installation is the
shared `pinnedInstallAccepted` core: a refused installation cancels the registration and reports the refusal to
the accept loop, which closes the accepted connection and stops accepting. Success wraps the user body with
the serving group report and `PinnedConn.serve`'s close-on-exit lifetime, commits the body's terminal through
the private slot, and enqueues it non-blockingly as a task item on the accepting worker's owner lane whose token
carries the raw-throw handler for every step of the body chain; the returned handle is discarded so a parked
body never delays the next accept. A raw throw before the body produces a terminal is reported to the group
(terminal error and accept stop), closes the accepted connection, and is committed as `.error`; a raw throw
after the terminal claimed the slot is rethrown unchanged. -/
private def servePinnedLaunch (e : Executor cap) (group : GroupListeners)
    (cap : Sched.Executor.OwnerStop Task.Item) (session : Nat)
    (body : PinnedConn → Pinned Unit) (c : Conn) (id : Nat) (slot : ServeBodySlot)
    (stepCtx : Task.Ctx) :
    Task.EAsync IO.Error (Except IO.Error Unit) := do
  let installed : Except IO.Error PinnedInstallation ←
    try pure (.ok (← pinnedInstallAccepted e c))
    catch installError => pure (.error installError)
  match installed with
  | .error installError =>
      monadLift (Sched.Executor.OwnerStop.cancel cap id)
      pure (.error installError)
  | .ok installed =>
      let wrapped := PinnedConn.serve
        (groupReportPinnedServing e group installed.worker body) installed.pc
      let baseCtx : Task.Ctx := { stepCtx.rebind installed.worker with lifecycle := e.taskLifecycle? }
      let terminalClaimed ← monadLift (Std.Mutex.new (false : Bool))
      let cell ← monadLift (Task.Join.new : IO (Task.Join (Except IO.Error Unit)))
      let taskRef ← monadLift
        (IO.mkRef (none : Option (Task.Task (Except IO.Error Unit))))
      let onRaw : IO.Error → IO Unit := fun err => do
        let first ← terminalClaimed.atomically do
          if ← get then return false
          set true
          return true
        if first then
          group.recordTerminalError err
          group.abortAccepts e (some installed.worker)
          let closeFailure? ← closeAcceptedConnection c
          let outcome : Except IO.Error Unit :=
            match closeFailure? with
            | none => .error err
            | some closeError =>
                .error (.userError s!"{err}; closing the connection also failed: {closeError}")
          serveBodyCommit e session cap baseCtx id slot outcome
          match ← taskRef.get with
          | some h => Task.settleCompleted h (sharedPush e) outcome
          | none => pure ()
        else
          throw err
      let cancel ← monadLift (Task.Cancel.freshCleanup onRaw)
      let cancel := Task.Cancel.withLifecycle cancel e.taskLifecycle?
      let h : Task.Task (Except IO.Error Unit) := ⟨cell, cancel⟩
      let seedTask : IO Unit := do taskRef.set (some h)
      monadLift seedTask
      let committed := servePinnedBodyLaunched e session cap id slot terminalClaimed
        (Pinned.run wrapped installed.env)
      let item := Task.Item.ofIndexed (some cancel) (fun i => do
        match e.taskLifecycle? with
        | some lc => lc.noteFirstFire
        | none => pure ()
        committed.step (fun r ctx' => Task.settleCompleted h ctx'.resume r)
          { baseCtx.rebind i with cancel := cancel, lifecycle := e.taskLifecycle? })
      monadLift (pinnedOwnerPush e installed.worker item)
      match e.taskLifecycle? with
      | some lc => monadLift lc.noteSpawn
      | none => pure ()
      pure (.ok ())

/-- `servePinned`'s program on the caller's loop: the shared serving core with pinned admission tagging, the
caller's pre-opened owner-poll session, and the non-awaiting pinned launch. -/
private def servePinnedProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (closeAttempt : IO.Ref Bool) (count? : Option Nat) (session : Nat)
    (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error ServeOutcome :=
  serveProgram e hooks l closeAttempt count? true
    (fun group cap session =>
      fun c id slot stepCtx => servePinnedLaunch e group cap session body c id slot stepCtx)
    (some session)

/-- **Drive worker `0`'s executor loop on the calling thread with a caller-owned loop.** The driver loop matches
`Driver.blockOnCarrierLoop`, plus a bounded native poll when an idle `driveOnce` reports nothing to drive while
the executor is stopping: a close queued during the drain (for example a refused connection accepted after close)
or a raw submission is then observed while the serving program is still draining, instead of waiting for the
finish pumps. A raw submission's async wake ends the bounded poll at once, while its timeout bounds
executor-only completion latency; the finish path applies the loop's queue twice as before. -/
private def blockOnPinnedCarrierLoop (e : Executor cap) (lp : Io.CarrierLoop) (now : IO Nat)
    (finished : IO Bool) : IO Unit :=
  LeanIn.Sched.LaneProvenance.withLane e.ownerInstanceId 0 do
    -- Worker `0`'s targeted wake is this loop's raw native wheel wake: a close or an accepted foreign commit
    -- for this lane ends that poll without touching any other lane or layer. The previous slot is restored on
    -- exit, so a nested or sequential driver restores its outer wake.
    let wakePrev ← e.setWorkerWake 0 (some (npUvCtxWheelWake lp.nativeHandle))
    try
      let fire : Task.Item → IO Unit := fun it => do
        if e.isMetered then
          let t0 ← now
          it.fire
          let t1 ← now
          e.accrueAt 0 (t1 - t0)
        else it.fire
      let mut go := true
      while go do
        if ← finished then
          let _ ← npUvCtxRunNowait lp.nativeHandle
          let _ ← npUvCtxRunNowait lp.nativeHandle
          go := false
        else
          match ← e.takeFor 0 with
          | some it => fire it
          | none =>
            let drove ← lp.driveOnce true
            if !drove then
              -- **A stopping driver bounds a native poll instead of parking on the executor condition.** The
              -- bounded poll wakes at once on a raw submission's async wake, while the timeout bounds
              -- executor-only completion latency; before the close the park is the ordinary `waitForWork`.
              if ← e.isStopping then
                let _ ← lp.driveOnce true (idleWaitMs := some 5)
              else
                e.waitForWork
    finally
      let _ ← e.setWorkerWake 0 wakePrev
      pure ()

/-- **Drive the pinned serving program on the calling loop's worker-0 owner lane.** Installs the caller-loop
owner wake and worker `0`'s targeted native wake, opens the owner-poll session the program and its root's shared
route share, spawns the wrapper on worker `0`'s pinned lane with `Spawn.spawnCallerLaneOn`, and drives the loop
until the wrapper records the program's result in a locked cell. A refused root push is the stopped-lane race
path: the program never ran, and the caller retires the bound listener once. -/
private def runOnPinned (lp : Io.CarrierLoop) (e : Executor cap)
    (program : Nat → Task.EAsync IO.Error ServeOutcome) :
    IO (Except PinnedServeFailure Unit) := do
  -- Worker `0`'s targeted wake is the caller loop's raw native wheel wake; the loop driver saves and restores
  -- the same slot around its own drive, and this outer save/restore leaves no stale callback after the launch
  -- or its failures return.
  let wakePrev ← e.setWorkerWake 0 (some (npUvCtxWheelWake lp.nativeHandle))
  try
    lp.installOwnerWake (do
      let item := Task.Item.ofAction (pure ())
      let _ ← Sched.Executor.tryPushPinnedRaw e 0 (Task.Item.sendable item).val
      pure ())
    let session ← (Sched.Executor.beginOwnerPoll e : BaseIO Nat)
    try
      let done ← Std.Mutex.new (none : Option (Except PinnedServeFailure Unit))
      let wrapper : Task.Async Unit := ⟨fun k ctx => do
        let callbackStarted ← IO.mkRef false
        try
          (program session).step (fun r ctx' => do
            callbackStarted.set true
            let result : Except PinnedServeFailure Unit :=
              match r with
              | .ok .served => .ok ()
              | .ok .closedAdmission => .error (.refused .stoppedLane)
              | .error err => .error (.failed err)
            done.atomically do
              if (← get).isNone then set (some result)
            k () ctx') ctx
        catch err =>
          if ← callbackStarted.get then
            -- The program already recorded its terminal; a failure in the launch continuation belongs to the
            -- settlement path, so it is rethrown unchanged and the recorded result is not replaced.
            throw err
          else
            let result : Except PinnedServeFailure Unit := .error (.failed err)
            done.atomically do
              if (← get).isNone then set (some result)
            k () ctx⟩
      let launched ←
        try
          let _ ← Spawn.spawnCallerLaneOn e (some session) wrapper
          pure true
        catch err =>
          match err with
          | .userError message =>
              if message == Spawn.spawnCallerLaneClosedMessage then pure false else throw err
          | _ => throw err
      if !launched then
        pure (.error (.refused .stoppedLane))
      else
        let finished : IO Bool := do
          return (← done.atomically do pure (← get)).isSome
        blockOnPinnedCarrierLoop e lp IO.monoNanosNow finished
        match ← done.atomically do pure (← get) with
        | some result => pure result
        | none =>
            throw (.userError
              "Runtime.servePinned: the pinned serving program stopped before recording a result")
    finally
      finishOwnerPollIO e session
  finally
    let _ ← e.setWorkerWake 0 wakePrev
    pure ()

/-- The pre-start checks shared by `servePinned` and `servePinnedListener`, in order: the caller owns `lp`,
the calling thread has a registered carrier loop, and the supplied executor is not stopping. -/
private def pinnedServePreflight (lp : Io.CarrierLoop) (e : Executor cap) :
    IO (Option PinnedServeRefusal) := do
  let callerTid := (← IO.getTID).toNat
  match ← lp.ownerTid? with
  | none => return some .nonOwner
  | some owner =>
      unless owner == callerTid do
        return some .nonOwner
  unless ← Io.ownsCarrierLoop do
    return some .unregisteredThread
  if ← e.isStopping then
    return some .stoppedLane
  return none

/-- **The post-bind pinned serve body shared by `servePinned` and `servePinnedListener`.** Allocates the one
close attempt, queries the route and the caller-supplied endpoint (lazily, so an endpoint query failure takes
the same rollback as the announce), announces endpoint and route, drives the pinned serving program on the
caller's loop, then closes the listener once after the result and applies any queued close work. A startup or
driver exception closes the listener at most once and applies the queue twice before it is rethrown, with a
cleanup failure appended as context. -/
private def servePinnedOnListener (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (l : Listener) (count? : Option Nat) {α : Type}
    (endpoint : IO α) (announce : α → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Except PinnedServeFailure Unit) := do
  let closeAttempt ← newServeCloseAttempt
  try
    let ep ← endpoint
    let route ← Listener.routeOf l
    announce ep route
    let result ← runOnPinned lp e
      (fun session => servePinnedProgram e hooks l closeAttempt count? session body)
    let closedAlready ← closeAttempt.get
    closeListenerOnce closeAttempt l
    unless closedAlready do
      let _ ← Io.npUvRunNowait
      let _ ← Io.npUvRunNowait
    pure result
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

/-- **Serve one listener on the caller's own carrier loop with pinned per-connection bodies.** The caller creates
and registers `lp` through `Runtime.withCarrierLoop`; this route binds `addr` on that same loop, announces the
bound address and its route, and accepts on it while its calling thread drives worker `0`'s lane on `lp`. It
creates, registers, stops and frees no loop and starts no carrier, so the loop survives the call and a later
operation on it stays the caller's to issue.

**Typed pre-start refusals.** Before binding or announcing, the call checks the supplied loop and thread shape
in order: `.nonOwner` when `lp` has no owner or is owned by another thread; `.unregisteredThread` when the
calling thread owns `lp` but has not registered a carrier loop for itself; and `.stoppedLane` when the supplied
executor is stopping. A refused call returns `.error (.refused ...)` and binds no listener, calls no announce,
and launches no body.

**Accept and launch shape.** The serving program runs on worker `0`'s pinned lane of the calling loop, so its
accept continuation stays on the calling thread rather than on a carrier at index `1+`. Each accepted
connection gets a private serving body slot and a stop registration under worker `0`'s `OwnerStop` capability
before its body is launched. The body's pinned delivery route is installed before its first step through the
same installation core `Conn.servePinned` uses, and the body runs on the accepting worker's owner lane through
`PinnedConn.serve`'s close-on-return/failure lifetime. The launch is non-blocking: the accept loop continues
while a body stays parked, and every admitted body's actual terminal is awaited through the private slot and
the owner-poll session before the call returns.

**Stop, failure and close.** A body failure records the group terminal error and stops accepting before the
body's connection closes. When the executor stops while a body is in flight, the drain waits for that body's
actual terminal rather than for the stop mark. If a later accepted connection finds worker `0`'s admission
closed after stop, its connection is closed without launching a body and, after draining the bodies already
admitted, the call reports `.error (.refused .stoppedLane)`. `count? = some n` admits at most `n` connections
without accepting further connections; `count? = some 0` returns without accepting; `count? = none` accepts
until an accept, launch or body failure stops it or the accept side is stopped. `announce` receives the bound
address and route.

The serving result keeps `Runtime.serveShared`'s precedence: the first recorded terminal handler, accept,
install or launch failure is primary, a refused accept stop is appended as context, then a drained body error;
the listener is closed once after the drain, with its close failure appended to a serving failure or reported
alone. A failed installation closes that accepted connection and ends the accept loop. Bind, address/route
queries and `announce` remain startup `IO` exceptions with the same at-most-once listener close and two-pump
rollback as `Runtime.serveShared`; a root refused before the program is admitted closes the bound listener once
and returns `.error (.refused .stoppedLane)`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def servePinned (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Except PinnedServeFailure Unit) := do
  match ← pinnedServePreflight lp e with
  | some refusal => return .error (.refused refusal)
  | none => pure ()
  let l ← Listener.bind addr
  servePinnedOnListener lp e hooks l count? (Listener.sockName l) announce body

/-- **Serve one already-bound listener on the caller's own carrier loop with pinned per-connection bodies.**
The caller creates and registers `lp` through `Runtime.withCarrierLoop` and binds `l` on that same loop (for a
path listener, `LeanIn.Net.Unix.listener`); this route announces the caller's `endpoint` and the listener's
route, then accepts on `l` while its calling thread drives worker `0`'s lane on `lp`. It creates, registers,
stops and frees no loop and starts no carrier, so the loop survives the call and a later operation on it stays
the caller's to issue. `endpoint` is the caller-supplied announcement value and `announce` receives it
unchanged with the route: no address is queried, and no IP address is fabricated for a path listener.

**Typed pre-start refusals.** Before announcing or closing the supplied listener, the call checks the supplied
loop and thread shape in order: `.nonOwner` when `lp` has no owner or is owned by another thread;
`.unregisteredThread` when the calling thread owns `lp` but has not registered a carrier loop for itself; and
`.stoppedLane` when the supplied executor is stopping. A refused call returns `.error (.refused ...)`, calls no
announce, launches no body and leaves the supplied listener untouched for the caller to use or close.

**Accept and launch shape.** The serving program runs on worker `0`'s pinned lane of the calling loop, so its
accept continuation stays on the calling thread rather than on a carrier at index `1+`. Each accepted
connection gets a private serving body slot and a stop registration under worker `0`'s `OwnerStop` capability
before its body is launched. The body's pinned delivery route is installed before its first step through the
same installation core `Conn.servePinned` uses, and the body runs on the accepting worker's owner lane through
`PinnedConn.serve`'s close-on-return/failure lifetime. The launch is non-blocking: the accept loop continues
while a body stays parked, and every admitted body's actual terminal is awaited through the private slot and
the owner-poll session before the call returns.

**Stop, failure and close.** A body failure records the group terminal error and stops accepting before the
body's connection closes. When the executor stops while a body is in flight, the drain waits for that body's
actual terminal rather than for the stop mark. If a later accepted connection finds worker `0`'s admission
closed after stop, its connection is closed without launching a body and, after draining the bodies already
admitted, the call reports `.error (.refused .stoppedLane)`. `count? = some n` admits at most `n` connections
without accepting further connections; `count? = some 0` returns without accepting; `count? = none` accepts
until an accept, launch or body failure stops it or the accept side is stopped.

The serving result keeps `Runtime.serveShared`'s precedence: the first recorded terminal handler, accept,
install or launch failure is primary, a refused accept stop is appended as context, then a drained body error;
the listener is closed once after the drain, with its close failure appended to a serving failure or reported
alone. A failed installation closes that accepted connection and ends the accept loop. Route queries and
`announce` remain startup `IO` exceptions with the same at-most-once listener close and two-pump rollback as
`Runtime.serveShared`; a root refused before the program is admitted closes the listener once and returns
`.error (.refused .stoppedLane)`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def servePinnedListener (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (l : Listener) (count? : Option Nat) {α : Type}
    (endpoint : α) (announce : α → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Except PinnedServeFailure Unit) := do
  match ← pinnedServePreflight lp e with
  | some refusal => return .error (.refused refusal)
  | none => pure ()
  servePinnedOnListener lp e hooks l count? (pure endpoint) announce body

/-- **The typed reasons a rehomed serve call refuses or fails.** `.refused` carries a placement or lane refusal
before a listener is bound or while a connection is being transferred; `.failed` carries an ordinary serving
`IO.Error` with the precedence `Runtime.serveShared` reports. -/
inductive RehomedServeFailure where
  /-- A placement, target-list or stopped-lane refusal. -/
  | refused (reason : WorkerPlacementRefusal)
  /-- A serving failure: accept, rehome, launch, body, drain, stop or listener-close failure. -/
  | failed (cause : IO.Error)
deriving Inhabited

instance : Repr RehomedServeFailure where
  reprPrec value _ :=
    match value with
    | .refused reason => Repr.reprPrec reason 0
    | .failed cause => Repr.reprPrec (toString cause) 0

/-- Whether a duplicate value appears in `xs`. -/
private def rehomedHasDuplicate {α : Type} [BEq α] (xs : List α) : Bool :=
  match xs with
  | [] => false
  | x :: rest => rest.any (fun y => y == x) || rehomedHasDuplicate rest

/-- The `n`-th entry of a non-empty target list, modulo its length. -/
private def rehomedNth? : List (Nat × Io.CarrierLoop) → Nat → Option (Nat × Io.CarrierLoop)
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: rest, n + 1 => rehomedNth? rest n

/-- Round-robin target selection by accepted ordinal over the non-empty ordered target list. -/
private def rehomedPickAt (head : Nat × Io.CarrierLoop)
    (tail : List (Nat × Io.CarrierLoop)) (n : Nat) : Nat × Io.CarrierLoop :=
  let len := 1 + tail.length
  let k := n % len
  if k == 0 then
    head
  else
    match rehomedNth? tail (k - 1) with
    | some pair => pair
    | none => head

/-- Validate every `(worker, target)` pair in order. -/
private def serveRehomedCheckPairs (e : Executor cap) (acceptor : Io.CarrierLoop)
    (callerTid : Nat) : List (Nat × Io.CarrierLoop) →
    IO (Except WorkerPlacementRefusal Unit)
  | [] => do
      if ← e.isStopping then
        return .error .stoppedLane
      else
        return .ok ()
  | (worker, target) :: rest => do
      if worker >= e.workerCount || worker == 0 then
        return .error .invalidWorker
      match ← target.ownerTid? with
      | none => return .error .invalidWorker
      | some owner =>
          match ← Sched.Executor.startedLoopHandle? e worker with
          | none => return .error .invalidWorker
          | some handle =>
              if target.nativeHandle != handle then
                return .error .foreignWorker
              if target.nativeHandle == acceptor.nativeHandle || owner == callerTid then
                return .error .foreignWorker
              serveRehomedCheckPairs e acceptor callerTid rest

/-- Typed preflight before any listener is bound, announced or served. -/
private def serveRehomedPreflight (e : Executor cap) (acceptor : Io.CarrierLoop)
    (targets : List (Nat × Io.CarrierLoop)) : IO (Except WorkerPlacementRefusal Unit) := do
  let callerTid := (← IO.getTID).toNat
  unless ← Io.ownsCarrierLoop do
    return .error .foreignWorker
  match ← acceptor.ownerTid? with
  | none => return .error .foreignWorker
  | some owner =>
      unless owner == callerTid do
        return .error .foreignWorker
  if targets.isEmpty then
    return .error .invalidWorker
  let workers := targets.map (fun pair => pair.1)
  let handles := targets.map (fun pair => pair.2.nativeHandle)
  if rehomedHasDuplicate workers || rehomedHasDuplicate handles then
    return .error .invalidWorker
  serveRehomedCheckPairs e acceptor callerTid targets

/-- Remember the first typed refusal recorded while serving. -/
private def recordRehomedRefusal (cell : Std.Mutex (Option WorkerPlacementRefusal))
    (reason : WorkerPlacementRefusal) : IO Unit :=
  cell.atomically do
    if (← get).isNone then
      set (some reason)

/-- Close a connection whose rehomed launch could not start, appending any close failure as context after the
original failure. -/
private def closeRehomedRefusal (c : Conn) (refusal : IO.Error) : IO IO.Error := do
  let closeFailure? ← closeAcceptedConnection c
  match closeFailure? with
  | none => pure refusal
  | some closeError =>
      pure (.userError s!"{refusal}; closing the connection also failed: {closeError}")

/-- Whether a target chosen at preflight is stopping or has been released. -/
private def rehomedTargetStopped (e : Executor cap) (worker : Nat)
    (target : Io.CarrierLoop) : IO Bool := do
  if ← e.isStopping then
    return true
  match ← Sched.Executor.startedLoopHandle? e worker with
  | none => return true
  | some handle =>
      if handle != target.nativeHandle then
        return true
      else
        match ← target.ownerTid? with
        | none => return true
        | some _ => return false

/-- The stop-safe delivery push published on a rehomed connection: target the chosen worker's home lane while
admission is open, and offer a refused delivery to the serving route's live worker-0 owner-poll session instead
of discarding it. -/
private def rehomedDeliveryPush (e : Executor cap) (worker : Nat) (session : Nat) :
    Task.Item → BaseIO Unit :=
  fun it => do
    match ← Sched.Executor.tryPushHomeRaw e worker (Task.Item.sendable it).val with
    | .accepted => pure ()
    | .refused  => Sched.Executor.offerOwnerItem e session (Task.Item.sendable it).val

/-- Queue one best-effort close pump on the target worker's home lane after a target-loop close submission: a
no-cancel `Task.Item.ofAction` whose action, wrapped in `try`/`catch` so it can never escape `Task.Item.fireWith`
and end the target carrier, runs on the target owner and, when the thread still owns `target` and the started
loop handle is `none` (a live cleared-handle fault) or matches `target.nativeHandle`, applies the loop's queued
close submission with two non-blocking `npUvCtxRunNowait` calls. The item is pushed through
`Sched.Executor.tryPushHomeRaw`; a refused push is ignored because the pump is auxiliary and best-effort. -/
private def scheduleRehomedClosePump (e : Executor cap) (worker : Nat)
    (target : Io.CarrierLoop) : IO Unit := do
  let item := Task.Item.ofAction do
    try
      let here := (← IO.getTID).toNat
      let ownerOk := (← target.ownerTid?) == some here
      let handleOk ← do
        match ← Sched.Executor.startedLoopHandle? e worker with
        | none => pure true
        | some handle => pure (handle == target.nativeHandle)
      if ownerOk && handleOk then
        let _ ← npUvCtxRunNowait target.nativeHandle
        let _ ← npUvCtxRunNowait target.nativeHandle
        pure ()
      else
        pure ()
    catch _ => pure ()
  let _ ← Sched.Executor.tryPushHomeRaw e worker (Task.Item.sendable item).val
  pure ()

/-- The buffered body run on the target worker's owner step. It verifies target-loop ownership before any body
step; a mismatch records `.foreignWorker`, closes the moved connection once, schedules the target-owner close
pump, commits the slot error and stops accepting without running the body. On a match it builds the direct-view
plan before publishing the stop-safe serving delivery route on the original moved connection — the target
worker's home lane while open, with a refused delivery offered to the worker-0 owner-poll session — as both
route pushes, and runs the inline body with a first-wins terminal whose close and commit follow
`serveSingleOwner`'s precedence; every first-claim terminal schedules the target-owner close pump right after
the close attempt. A raw throw after the first terminal claim is recorded once as the group terminal error and
stops accepting without overwriting the slot, closing or committing again; it does not rethrow to the target
carrier. -/
private def serveRehomedBodyAction (e : Executor cap) (session : Nat)
    (stopCap : Sched.Executor.OwnerStop Task.Item) (group : GroupListeners)
    (refusal : Std.Mutex (Option WorkerPlacementRefusal))
    (worker : Nat) (target : Io.CarrierLoop)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit)
    (id : Nat) (slot : ServeBodySlot) (moved : Conn) (ctx : Task.Ctx) : IO Unit := do
  let here := (← IO.getTID).toNat
  let ownerOk := (← target.ownerTid?) == some here
  let acceptedOk := (← Conn.acceptedLoopId? moved) == some here
  let handleOk := (← Sched.Executor.startedLoopHandle? e worker) == some target.nativeHandle
  if !(ownerOk && acceptedOk && handleOk) then
    recordRehomedRefusal refusal .foreignWorker
    let refusalErr : IO.Error :=
      .userError
        s!"Runtime.serveRehomed: the rehomed connection or its target loop did not belong to worker {worker} on the serving thread"
    let outcome ← closeRehomedRefusal moved refusalErr
    scheduleRehomedClosePump e worker target
    group.recordTerminalError outcome
    group.abortAccepts e none
    serveBodyCommit e session stopCap ctx id slot (.error outcome)
  else
    let started ← Std.Mutex.new (false : Bool)
    let b : SingleOwnerBody cap :=
      { e := e, session := session, stopCap := stopCap, ctx := ctx, id := id, slot := slot,
        group := group, conn := moved, started := started }
    let pumpClose : IO Unit := scheduleRehomedClosePump e worker target
    let terminal : Except IO.Error Unit → IO Unit := fun r =>
      singleOwnerTerminal b r (afterClose := pumpClose)
    let handleThrow : IO.Error → IO Unit := fun err => do
      let first ← b.claim
      if first then
        terminal (.error err)
      else
        group.recordTerminalError err
        group.abortAccepts e none
    let completion : LeanIn.Async.CompletionOf IO.Error Unit :=
      { done := fun () => do
          let first ← b.claim
          if first then terminal (.ok ()) else pure ()
        fail := fun err => do
          let first ← b.claim
          if first then terminal (.error err) else pure () }
    let plan := Io.directViewPlan moved handleThrow
    let planned : Except IO.Error (Option Conn) ←
      try
        pure (.ok (← plan.run))
      catch err => pure (.error err)
    match planned with
    | .error err => handleThrow err
    | .ok view? =>
        let published : Except IO.Error Unit ←
          try
            let push := rehomedDeliveryPush e worker session
            Conn.setDelivery moved push push
            pure (.ok ())
          catch err => pure (.error err)
        match published with
        | .error err => handleThrow err
        | .ok () =>
            let c' : Conn :=
              match view? with
              | some direct => direct
              | none => moved
            try
              body c' completion
            catch err => handleThrow err

/-- The body task launched on the chosen target worker's home lane. -/
private def serveRehomedBodyTask (e : Executor cap) (session : Nat)
    (stopCap : Sched.Executor.OwnerStop Task.Item) (group : GroupListeners)
    (refusal : Std.Mutex (Option WorkerPlacementRefusal))
    (worker : Nat) (target : Io.CarrierLoop)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit)
    (id : Nat) (slot : ServeBodySlot) (moved : Conn) : Task.Async Unit :=
  ⟨fun k ctx => do
    try
      serveRehomedBodyAction e session stopCap group refusal worker target body id slot moved ctx
    catch err =>
      group.recordTerminalError err
      group.abortAccepts e none
    k () ctx⟩

/-- Transfer one accepted connection to its round-robin target and launch the body task on that worker's home
lane. A rehome or spawn refusal closes the connection exactly once, retires the slot's stop registration,
commits the slot error and stops accepting; a refused target-worker spawn also schedules the best-effort
target-owner close pump after the moved connection's close submission (a stopped lane may refuse that home push,
which target teardown covers). Stopped-lane failures record closed admission so the route reports
`.refused .stoppedLane`, while other launch failures record a terminal error or typed refusal and return `.ok`
so the accept loop never closes the connection a second time and still drains the settled slot. -/
private def serveRehomedLaunch (e : Executor cap) (session : Nat)
    (stopCap : Sched.Executor.OwnerStop Task.Item) (group : GroupListeners)
    (refusal : Std.Mutex (Option WorkerPlacementRefusal)) (ordinal : Std.Mutex Nat)
    (targetHead : Nat × Io.CarrierLoop) (targetTail : List (Nat × Io.CarrierLoop))
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit)
    (c : Conn) (id : Nat) (slot : ServeBodySlot) (stepCtx : Task.Ctx) :
    Task.EAsync IO.Error (Except IO.Error Unit) := do
  let n ← monadLift (show IO Nat from
    ordinal.atomically do
      let n ← get
      set (n + 1)
      return n)
  let (worker, target) := rehomedPickAt targetHead targetTail n
  let rehomed : Except IO.Error Conn ←
    try
      pure (.ok (← Conn.rehome c target))
    catch err => pure (.error err)
  match rehomed with
  | .error cause =>
      let failure ← monadLift (show IO IO.Error from closeRehomedRefusal c cause)
      let stopped ← monadLift (show IO Bool from rehomedTargetStopped e worker target)
      monadLift (Sched.Executor.OwnerStop.cancel stopCap id)
      monadLift (serveBodyCommit e session stopCap stepCtx id slot (.error failure))
      if stopped then
        monadLift (group.recordClosedAdmission)
      else
        monadLift (group.recordTerminalError failure)
      monadLift (group.abortAccepts e none)
      pure (.ok ())
  | .ok moved =>
      let spawned : Except WorkerPlacementRefusal (Task.Task Unit) ←
        monadLift (show IO (Except WorkerPlacementRefusal (Task.Task Unit)) from
          Spawn.spawnOn e worker
            (serveRehomedBodyTask e session stopCap group refusal worker target body id slot moved))
      match spawned with
      | .ok _ => pure (.ok ())
      | .error reason =>
          let launchFailure : IO.Error :=
            .userError s!"Runtime.serveRehomed: worker {worker} refused the rehomed body launch"
          let failure ← monadLift (show IO IO.Error from closeRehomedRefusal moved launchFailure)
          monadLift (show IO Unit from scheduleRehomedClosePump e worker target)
          monadLift (Sched.Executor.OwnerStop.cancel stopCap id)
          monadLift (serveBodyCommit e session stopCap stepCtx id slot (.error failure))
          match reason with
          | .stoppedLane => monadLift (group.recordClosedAdmission)
          | .foreignWorker => monadLift (recordRehomedRefusal refusal .foreignWorker)
          | .invalidWorker => monadLift (recordRehomedRefusal refusal .invalidWorker)
          monadLift (group.abortAccepts e none)
          pure (.ok ())

/-- The serving program for `Runtime.serveRehomed`: the shared serving core with pinned admission tagging, the
worker-0 owner-poll session, a round-robin ordinal shared across accepted connections, and the rehome launcher. -/
private def serveRehomedProgram (e : Executor cap) (hooks : Hooks) (l : Listener)
    (closeAttempt : IO.Ref Bool) (count? : Option Nat)
    (targetHead : Nat × Io.CarrierLoop) (targetTail : List (Nat × Io.CarrierLoop))
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit)
    (refusal : Std.Mutex (Option WorkerPlacementRefusal)) :
    Task.EAsync IO.Error ServeOutcome := do
  let ordinal ← (monadLift (show IO (Std.Mutex Nat) from Std.Mutex.new (0 : Nat)) :
    Task.EAsync IO.Error (Std.Mutex Nat))
  serveProgram e hooks l closeAttempt count? true
    (fun group stopCap session =>
      fun c id slot stepCtx =>
        serveRehomedLaunch e session stopCap group refusal ordinal targetHead targetTail body c id
          slot stepCtx)
    none

/-- **Serve one listener on the calling thread's carrier loop and rehome each accepted connection to a chosen
worker's started carrier loop.** The caller creates, registers and owns `acceptor` through
`Runtime.withCarrierLoop`; this route binds `addr` on that same loop, announces the bound address and route, and
accepts on it while `Runtime.runOn acceptor e` drives the calling thread. It creates, registers, stops and frees
no loop and starts no carriers.

`targets` is an ordered, non-empty list of `(worker, loop)` pairs. The `n`-th accepted connection, counting
accepted ordinals from zero, uses `targets[n % targets.length]` and moves with public `Conn.rehome` to that
target loop; the moved connection's `Conn.acceptedLoopId?` names the target carrier's owner thread. The buffered
body then runs inline on the target worker's owner lane through `Spawn.spawnOn`, launched non-blockingly so a
parked body does not stop the accept loop from accepting further connections. Worker `0` is reserved for the
acceptor driver on this route and is never a valid target; use `Runtime.serveSingleOwner` for worker-0 local
serving.

**Typed preflight refusals.** Before binding or announcing, the call checks, in order: the calling thread owns a
registered carrier loop and `acceptor` is owned by it; the target list is non-empty with no duplicate worker
index or native loop handle; every `(worker, loop)` has `worker < e.workerCount`, `worker ≠ 0`, a bound target
owner, a started loop handle for that worker matching the target loop, and a target distinct from the acceptor
and the caller's own loop; and the executor is not stopping. A refused call returns `.error (.refused ...)` as
`.foreignWorker`, `.invalidWorker` or `.stoppedLane`, binds no listener, calls no announce and runs no body. A
target loop released after preflight is refused at rehome or launch rather than woken on a freed handle.

**Rehome, launch and body shape.** Each accepted connection gets the same private `ServeBodySlot`, stop-hook
registration and worker-0 owner-poll session accounting as `Runtime.serveShared`; the serving owner capability
remains worker `0`'s, so a target worker's terminal settle commits foreign to that capability and runs on worker
`0`'s pinned lane or, after stop refused the commit, through the existing worker-0 owner-poll session. A body
task verifies on the target owner thread that the target loop's owner is this thread, the moved connection names
it in `Conn.acceptedLoopId?`, and the target still matches `Executor.startedLoopHandle?`; a mismatch records a
first typed `.foreignWorker` refusal, closes the moved connection once, commits the slot error and stops
accepting without running the body. The body is the inline buffered shape
`Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit` (the same shape as `Runtime.serveSingleOwner`), not an
asynchronous `Shared` handler: it runs on the target owner step and cannot suspend or await a `Task.Async`, and a
body that returns without calling `done` or `fail` stays unsettled like a parked `serveSingleOwner` body. An
asynchronous handler belongs on the existing `Runtime.servePinned`/`Runtime.serveShared` routes or on a
caller-launched `Spawn.spawnOn` plus `Conn.rehome`.

**Direct raw-slot admission and general fallback.** Before publishing any delivery route, the body task asks the
internal `Io.directViewPlan` about the moved connection, so a fresh rehomed connection's empty route cell
qualifies when it is non-pinned, ownerless, belongs to the target loop and the target thread is that loop's
owner. On a direct view it publishes the stop-safe serving route on the original moved connection with
`Conn.setDelivery` (the direct view shares that route cell): both pushes target the chosen worker's home lane
through `Executor.tryPushHomeRaw` while admission is open and, on refusal, offer the item to the serving route's
live worker-0 owner-poll session (`Executor.offerOwnerItem`), so a general-fallback completion is never silently
discarded. It then runs the body on the direct view inline on the target owner lane; raw leaves `recvRaw`,
`recvStallRaw`, `sendRaw` and `sendAllRaw` called from that owner step take the existing direct slot table and
increment `CarrierLoop.directOpCounts` hits. Every other shape falls back to the unchanged general path with the
same published route, including a cross-thread call, an occupied same-direction direct slot, the
withdrawable/timeout/control raw forms, awaited `Conn` operations, a default context or a pinned connection;
those calls increment the fallback counter. A direct view itself still refuses `Conn.setDelivery` as before.
Per-connection accept, `ServeBodySlot`, `OwnerStop` registration and commit, and the accept loop remain on the
general accounting path; this route claims no timing or throughput bound.

**Stop, failure and close.** After a rehomed connection's terminal close is submitted on the target loop — from
a body terminal, the target-owner pre-check mismatch close, or a refused target-worker spawn — the target owner
lane runs a best-effort home-lane close pump (`npUvCtxRunNowait` twice) so the queued close submission is
applied promptly and the peer observes EOF without waiting for another connection, wake, stop or loop teardown.
A body failure or pre-terminal raw throw records the group terminal error and stops
accepting before closing the connection once, then commits the resulting outcome through the shared slot. A raw
throw after the first terminal claim — from the body or a direct-view callback — is caught at the body-task
boundary, recorded once as the group terminal error (first-wins), and stops accepting without overwriting the
slot terminal, closing the connection or committing again; the body task completes normally so the target
carrier stays alive and usable, and the route reports `.failed` with the unchanged error unless an earlier
failure or typed refusal took precedence. When the
executor stops, an accepted connection that finds worker `0`'s admission closed is closed with no body and, after
the admitted bodies drain, the call reports `.error (.refused .stoppedLane)`. A rehome refusal closes the
original connection once, retires the registration, settles the slot and stops accepting; it is reported as
`.refused .stoppedLane` when the executor or target loop is stopping or released and `.failed` otherwise. A
refused target-worker spawn closes the moved connection once, settles the slot and reports `.refused .stoppedLane`
for a closed lane or the typed target refusal otherwise. `count? = some n` admits at most `n` connections and
`count? = none` accepts until a failure or accept stop; the listener is closed at most once after the drain,
with its failure appended to a serving failure or reported alone, and bind, query or `announce` failures keep
`Runtime.serveShared`'s at-most-once close and two-pump rollback with the original failure first and any cleanup
failure after it. Every admitted body's actual terminal is drained before the call returns, so no accepted body
is lost behind a stop.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def serveRehomed (e : Executor cap) (acceptor : Io.CarrierLoop)
    (targets : List (Nat × Io.CarrierLoop))
    (hooks : Hooks) (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit) :
    IO (Except RehomedServeFailure Unit) := do
  match ← serveRehomedPreflight e acceptor targets with
  | .error reason => return .error (.refused reason)
  | .ok () => pure ()
  match targets with
  | [] => return .error (.refused .invalidWorker)
  | head :: tail =>
      let l ← Listener.bind addr
      let closeAttempt ← newServeCloseAttempt
      let result ←
        try
          let boundAddr ← Listener.sockName l
          let route ← Listener.routeOf l
          announce boundAddr route
          let refusal ← Std.Mutex.new (none : Option WorkerPlacementRefusal)
          let outcome : Except IO.Error ServeOutcome ←
            runOn acceptor e (serveRehomedProgram e hooks l closeAttempt count? head tail body refusal)
          let refusal? ← refusal.atomically do pure (← get)
          pure (match outcome with
            | .ok .served =>
                match refusal? with
                | some reason => .error (.refused reason)
                | none => .ok ()
            | .ok .closedAdmission => .error (.refused .stoppedLane)
            | .error cause =>
                match refusal? with
                | some reason => .error (.refused reason)
                | none => .error (.failed cause))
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
      pure result

/-- **The loopback address a scenario binds**: `127.0.0.1` and a port. -/
def loopback (port : UInt16 := 0) : Std.Net.SocketAddress :=
  .v4 ⟨⟨#v[127, 0, 0, 1]⟩, port⟩

/-! ## Parked-lane attach

A bounded per-lane mailbox home and the loop attached to one captured owner lane. The home is a bounded
channel of offered pending items with an opaque per-item completion cell; an attached loop parks on the home
across wake cycles, runs a supplied step on the captured lane, settles that item's ticket, and re-arms on the
same lane. Close drains accepted items to `.closed`; first-wins cancellation closes admission, resolves the
lane stop handle, and settles pending tickets once; step failure exits `.failed` and typed domain termination
is `Step.exit`.
-/
namespace ParkedLane

/-- Typed exit of an attached lane loop. -/
inductive Exit (δ : Type) where
  | done (value : δ)
  | closed
  | cancelled (reason : IO.Error)
  | failed (cause : IO.Error)

/-- What one handled item asks the loop to do after its ticket is settled. -/
inductive Step (β δ : Type) where
  | continue (value : β)
  | exit (value : β) (result : δ)

/-- The completion cell behind a ticket. Its waiters are stored with their own contexts, so a ticket resolved
from a thread owning no queue delivers each waiter on that waiter's shared route. -/
private structure TicketState (β : Type) where
  value : Option (Except IO.Error β) := none
  waiters : List (Task.Ctx × (Except IO.Error β → Task.Ctx → IO Unit)) := []

private structure TicketImpl (β : Type) where
  state : Std.Mutex (TicketState β)

namespace Ticket
private structure Spec (β : Type) where
  ty : Type
  ofImpl : TicketImpl β → ty
  toImpl : ty → TicketImpl β

private def specImpl (β : Type) : Spec β where
  ty := TicketImpl β
  ofImpl := id
  toImpl := id

private opaque spec (β : Type) : Spec β := specImpl β
end Ticket

/-- **An opaque per-offer completion path.** Produced only by an accepted offer and awaited through
`Ticket.await`; no constructor, field or eliminator is public. -/
def Ticket (β : Type) : Type := (Ticket.spec β).ty

namespace Ticket
private def ofImpl {β : Type} (i : TicketImpl β) : Ticket β := (Ticket.spec β).ofImpl i
private def toImpl {β : Type} (t : Ticket β) : TicketImpl β := (Ticket.spec β).toImpl t

/-- Settle a ticket cell first-wins and deliver its waiters on their own shared routes. -/
private def settleImpl {β : Type} (t : TicketImpl β) (v : Except IO.Error β) : IO Unit := do
  let (won, ws) ← t.state.atomically do
    let s ← get
    match s.value with
    | some _ => return (false, ([] : List (Task.Ctx × (Except IO.Error β → Task.Ctx → IO Unit))))
    | none =>
        set { s with value := some v, waiters := [] }
        return (true, s.waiters)
  if won then
    for entry in ws do
      let wctx := entry.1
      let k := entry.2
      let item : Task.Item := Task.Item.ofDeferred wctx (fun c => k v c)
      wctx.resumeShared item

/-- **Await the completion path of one offered item.** The first settlement is returned to every observer;
awaiting again after settlement returns the recorded value immediately and never cancels the item or the lane.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def await {β : Type} (t : Ticket β) : Task.EAsync IO.Error β :=
  ⟨fun k ctx => do
    let now? ← (Ticket.toImpl t).state.atomically do
      let s ← get
      match s.value with
      | some v => return some v
      | none =>
          set { s with waiters := (ctx, k) :: s.waiters }
          return none
    match now? with
    | some v => k v ctx
    | none => pure ()⟩
end Ticket

/-- The result of offering one item to a home. -/
inductive OfferResult (β : Type) where
  | offered (ticket : Ticket β)
  | full
  | closed

/-- One accepted mailbox item and its completion path. -/
private structure Pending (α β : Type) where
  a : α
  ticket : TicketImpl β

/-- The first-wins terminal claim of a home. The done value stays in the attached loop's typed environment; this
tag is independent of `δ` so cancellation can claim the same terminal cell from `Home.cancel`. -/
private inductive Terminal where
  | done
  | closed
  | cancelled (reason : IO.Error)
  | failed (cause : IO.Error)

/-- The in-flight step's ticket and its cancellation action. -/
private structure Active (β : Type) where
  ticket : TicketImpl β
  cancel : IO.Error → IO Unit

/-- The control state shared by a home and its attached loop, including the single-attach slot and the
first-wins terminal cell. -/
private structure Control (β : Type) where
  terminal : Option Terminal := none
  attached : Bool := false
  stopTask : Option (Task.Task Unit) := none
  stopPush : Option (Task.Item → BaseIO Unit) := none
  publishCancelled : Option (IO.Error → IO Unit) := none
  active : Option (Active β) := none
  retireWatch : Option (IO Unit) := none

private structure HomeImpl (α β : Type) where
  channel : Task.Sync.Channel (Pending α β)
  control : Std.Mutex (Control β)

namespace Home
private structure Spec (α β : Type) where
  ty : Type
  ofImpl : HomeImpl α β → ty
  toImpl : ty → HomeImpl α β

private def specImpl (α β : Type) : Spec α β where
  ty := HomeImpl α β
  ofImpl := id
  toImpl := id

private opaque spec (α β : Type) : Spec α β := specImpl α β
end Home

/-- **An opaque owner-created bounded per-lane mailbox home.** Produced only by `Home.new`; no constructor,
field or eliminator is public. -/
def Home (α β : Type) : Type := (Home.spec α β).ty

/-- The `ParkedLane.attach` refusal when the calling step carries no owner-stop capability. -/
def attachNoOwnerStopMessage : String :=
  "ParkedLane.attach: the calling step carries no owner-stop capability (Ctx.ownerStop), so its lane cannot be captured; call attach from a served handler or Runtime.runOn on a Runtime.withCarrierLoop loop"

/-- The `ParkedLane.attach` refusal when the calling step carries neither a current firing identity nor an
owner-wake route. -/
def attachNoIdentityMessage : String :=
  "ParkedLane.attach: the calling step carries neither a current firing identity nor an owner-wake route, so its lane cannot be captured; call attach from a runtime step on an executor lane"

/-- The `ParkedLane.attach` refusal when the calling step is not firing on its recorded owner lane. -/
def attachNotOwnerLaneMessage : String :=
  "ParkedLane.attach: the calling step is not firing on its recorded owner lane, so its lane cannot be captured; call attach from the lane whose owner-stop capability the step carries"

/-- The `ParkedLane.attach` refusal when the home already has an attached lane. -/
def attachAlreadyAttachedMessage : String :=
  "ParkedLane.attach: the home already has an attached lane, so this loop was not attached; create a fresh Home or reuse the existing Lane"

/-- The `ParkedLane.Home.new` refusal when the capacity is zero. -/
def homeCapacityMessage (capacity : Nat) : String :=
  s!"ParkedLane.Home.new: capacity {capacity} leaves no room for an offered item; create the home with capacity at least 1, and use Home.tryOffer when the caller must not park on a full mailbox"

/-- The ticket error when an unrun item settled because the lane exited. -/
def ticketLaneExitedMessage : String :=
  "ParkedLane: an offered item's ticket settled as the lane exited before the item ran; observe Lane.awaitExit for the done value and offer only while the home is open"

/-- The ticket error when an unrun item settled because the lane closed. -/
def ticketLaneClosedMessage : String :=
  "ParkedLane: an offered item's ticket settled as the lane closed before the item ran; stop offering before Home.close and settle or drain accepted offers"

/-- The ticket error when an unrun item settled because the lane was cancelled. -/
def ticketLaneCancelledMessage (reason : String) : String :=
  s!"ParkedLane: an offered item's ticket settled as the lane was cancelled before the item ran: {reason}; observe Lane.awaitExit and offer only while the home is open"

/-- The ticket error when an unrun item settled because the lane failed. -/
def ticketLaneFailedMessage (cause : String) : String :=
  s!"ParkedLane: an offered item's ticket settled as the lane failed before the item ran: {cause}; observe Lane.awaitExit and use a fresh home after a failed lane"

/-- The error an in-flight step's ticket settles with when the lane's cancellation cancels it. -/
def stepCancelledMessage : String :=
  "ParkedLane: the in-flight step was cancelled by the lane's cancellation and did not complete; observe Lane.awaitExit and retry on a fresh home"

/-- The error an unrun accepted item's ticket settles with for a terminal exit. -/
private def ticketErrorForTerminal : Terminal → IO.Error
  | .done => .userError ticketLaneExitedMessage
  | .closed => .userError ticketLaneClosedMessage
  | .cancelled reason =>
      .userError (ticketLaneCancelledMessage (toString reason))
  | .failed cause =>
      .userError (ticketLaneFailedMessage (toString cause))

/-- Retire the executor-close watcher registration, if one is still live, and clear the stored action. -/
private def retireWatchOf {α β : Type} (home : HomeImpl α β) : IO Unit := do
  let act? ← home.control.atomically do
    let c ← get
    set { c with retireWatch := none }
    return c.retireWatch
  match act? with
  | some act => act
  | none => pure ()

/-- Close admission and settle every queued accepted ticket with `err`, leaving no item in the mailbox. -/
private def closeAndSettleQueued {α β : Type} (home : HomeImpl α β) (err : IO.Error) : IO Unit := do
  Task.Sync.Channel.close home.channel
  let mut go := true
  while go do
    match ← Task.Sync.Channel.tryRecv home.channel (fun _ => pure ()) with
    | .value p => Ticket.settleImpl p.ticket (.error err)
    | .empty => go := false
    | .closed => go := false

namespace Home
private def ofImpl {α β : Type} (i : HomeImpl α β) : Home α β := (Home.spec α β).ofImpl i
private def toImpl {α β : Type} (h : Home α β) : HomeImpl α β := (Home.spec α β).toImpl h

/-- **Create an unattached bounded per-lane mailbox home.** Capacity zero is refused with a typed user error
naming the capacity. The capacity is the backpressure knob for `offer`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new {α β : Type} (capacity : Nat) : IO (Home α β) := do
  if capacity == 0 then
    throw (.userError (homeCapacityMessage capacity))
  let channel ← Task.Sync.Channel.new (Pending α β) capacity
  let control ← Std.Mutex.new ({} : Control β)
  return Home.ofImpl { channel := channel, control := control }

/-- **Offer one item, parking while the mailbox is full.** Returns `.offered ticket` once enqueued and `.closed`
when the home is closed or cancelled; it never returns `.full`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def offer {α β : Type} (h : Home α β) (a : α) : Task.Async (OfferResult β) :=
  ⟨fun k ctx => do
    let state ← Std.Mutex.new ({} : TicketState β)
    let ticket : TicketImpl β := ⟨state⟩
    (Task.Sync.Channel.send (Home.toImpl h).channel { a := a, ticket := ticket }).step
      (fun r ctx' =>
        k (match r with
          | .sent => .offered (Ticket.ofImpl ticket)
          | .closed => .closed
          | .full => .closed) ctx') ctx⟩

/-- **Try to offer one item without parking.** Returns `.offered ticket` if room, `.full` if full and open, and
`.closed` if closed or cancelled; a refusal enqueues nothing.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def tryOffer {α β : Type} (h : Home α β) (a : α) : IO (OfferResult β) := do
  let state ← Std.Mutex.new ({} : TicketState β)
  let ticket : TicketImpl β := ⟨state⟩
  match ← Task.Sync.Channel.trySend (Home.toImpl h).channel { a := a, ticket := ticket }
      (fun _ => pure ()) with
  | .sent => pure (.offered (Ticket.ofImpl ticket))
  | .full => pure .full
  | .closed => pure .closed

/-- **Close admission.** Idempotent and monotone; later offers are refused `.closed`. Accepted items stay
queued and are executed by the loop; once drained the loop exits `.closed`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close {α β : Type} (h : Home α β) : IO Unit :=
  Task.Sync.Channel.close (Home.toImpl h).channel

/-- **Request first-wins cancellation.** Claims terminal `.cancelled reason`, closes admission, resolves the
lane stop handle, settles every unprocessed ticket once, and cancels an in-flight step through the task
cancellation protocol. The lane exits `.cancelled reason` after the in-flight step's settlement/cleanup reaches
terminal. A no-op when the lane already terminated.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def cancel {α β : Type} (h : Home α β) (reason : IO.Error) : IO Unit := do
  let impl := Home.toImpl h
  let claimed ← impl.control.atomically do
    let c ← get
    match c.terminal with
    | some _ => return none
    | none =>
        set { c with terminal := some (.cancelled reason) }
        return some c
  match claimed with
  | none => pure ()
  | some c =>
      Task.Sync.Channel.close impl.channel
      match c.stopTask, c.stopPush with
      | some stop, some push => let _ ← Task.Task.cancel stop push ()
      | _, _ => pure ()
      let err := ticketErrorForTerminal (.cancelled reason)
      let mut go := true
      while go do
        match ← Task.Sync.Channel.tryRecv impl.channel (fun _ => pure ()) with
        | .value p => Ticket.settleImpl p.ticket (.error err)
        | .empty => go := false
        | .closed => go := false
      match c.active with
      | some active =>
          Ticket.settleImpl active.ticket (.error err)
          active.cancel err
      | none =>
          match c.publishCancelled with
          | some publish => publish reason
          | none => pure ()
          retireWatchOf impl
end Home

private structure LaneImpl (δ : Type) where
  exitCell : Task.Join (Exit δ)

namespace Lane
private structure Spec (δ : Type) where
  ty : Type
  ofImpl : LaneImpl δ → ty
  toImpl : ty → LaneImpl δ

private def specImpl (δ : Type) : Spec δ where
  ty := LaneImpl δ
  ofImpl := id
  toImpl := id

private opaque spec (δ : Type) : Spec δ := specImpl δ
end Lane

/-- **An opaque attached-lane handle.** Produced only by `attach`; observation is `Lane.awaitExit`. -/
def Lane (δ : Type) : Type := (Lane.spec δ).ty

namespace Lane
private def ofImpl {δ : Type} (i : LaneImpl δ) : Lane δ := (Lane.spec δ).ofImpl i
private def toImpl {δ : Type} (l : Lane δ) : LaneImpl δ := (Lane.spec δ).toImpl l

/-- **Observe the attached loop's typed exit.** Resolves once with `.done`, `.closed`, `.cancelled` or
`.failed`; returns immediately when already terminal and every observer sees the same value.
**Awaitability:** task-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def awaitExit {δ : Type} (l : Lane δ) : Task.Async (Exit δ) :=
  ⟨fun k ctx => do
    let cell := (Lane.toImpl l).exitCell
    match ← Task.Join.value? cell with
    | some e => k e ctx
    | none => Task.Join.onReady cell ctx (fun e ctx' => k e ctx')⟩
end Lane

/-- The captured owner-lane route: the foreign-safe pinned-lane dispatch, the fallback delivery route, and the
owner-stop registration/commit/cancel arbitration the loop's root, park wake, completion and re-arm use. -/
private structure LaneRoute where
  dispatch : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  fallback : Task.Item → BaseIO Unit
  registerOp : Task.Item → BaseIO (Option Nat)
  commitOp : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  commitOwnerOp : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  cancelOp : Nat → IO Unit
  ownerOrigin : Option Task.Ctx → BaseIO Bool

/-- The loop's captured route and typed environment. -/
private structure LoopEnv (α β δ : Type) where
  home : HomeImpl α β
  route : LaneRoute
  routePush : Task.Item → BaseIO Unit
  laneCtx : Task.Ctx
  exitCell : Task.Join (Exit δ)
  stopTask : Task.Task Unit
  step : Task.Task Unit → α → Task.EAsync IO.Error (Step β δ)

private def publishExit {α β δ : Type} (env : LoopEnv α β δ) (e : Exit δ) : IO Unit := do
  let _ ← Task.Join.resolveFirst? env.exitCell env.routePush e
  pure ()

private def publishTerminalExit {α β δ : Type} (env : LoopEnv α β δ) (t : Terminal) : IO Unit :=
  match t with
  | .done => pure ()
  | .closed => publishExit env .closed
  | .cancelled reason => publishExit env (.cancelled reason)
  | .failed cause => publishExit env (.failed cause)

/-- Commit one item onto the captured lane through the owner-stop registration arbitration: an accepted
registration is retired and the item queued either lane-only (`commitOwner`, when the origin is that lane) or
through the foreign commit with its wake. -/
private def commitToLane {α β δ : Type} (env : LoopEnv α β δ) (origin : Option Task.Ctx)
    (item : Task.Item) : IO Bool := do
  match ← env.route.registerOp item with
  | none => pure false
  | some id =>
      match ← env.route.ownerOrigin origin with
      | true =>
          let _ ← env.route.commitOwnerOp id item
          pure true
      | false =>
          let _ ← env.route.commitOp id item
          pure true

/-- One loop event fired on the captured lane. -/
private inductive LoopEvent (α β δ : Type) where
  | pump
  | recv (r : Task.Sync.RecvResult (Pending α β))
  | childDone (p : Pending α β) (r : Except IO.Error (Step β δ))
  | executorStop

/-- The loop engine: pump the home, run one step per accepted item, settle its ticket, re-arm on the captured
lane, and publish the typed exit when terminal. -/
private partial def runLoop {α β δ : Type} (env : LoopEnv α β δ)
    (ev : LoopEvent α β δ) (ctx : Task.Ctx) : IO Unit := do
  match ev with
  | .pump =>
      let term? ← env.home.control.atomically do return (← get).terminal
      match term? with
      | some t =>
          publishTerminalExit env t
          retireWatchOf env.home
      | none =>
          (Task.Sync.Channel.recv env.home.channel).step
            (fun r ctx' => runLoop env (.recv r) ctx') ctx
  | .recv r =>
      match r with
      | .empty =>
          let item : Task.Item := Task.Item.ofDeferred env.laneCtx (fun c => runLoop env .pump c)
          let _ ← commitToLane env (some ctx) item
          pure ()
      | .closed =>
          let term? ← env.home.control.atomically do return (← get).terminal
          match term? with
          | some t =>
              publishTerminalExit env t
              retireWatchOf env.home
          | none =>
              let claimed ← env.home.control.atomically do
                let c ← get
                match c.terminal with
                | some _ => return false
                | none => set { c with terminal := some .closed }; return true
              if claimed then
                closeAndSettleQueued env.home (ticketErrorForTerminal .closed)
                publishExit env .closed
                retireWatchOf env.home
              else
                let t2 ← env.home.control.atomically do
                  let c ← get
                  match c.terminal with
                  | some t => return t
                  | none => return Terminal.closed
                publishTerminalExit env t2
                retireWatchOf env.home
      | .value p =>
          let term? ← env.home.control.atomically do return (← get).terminal
          match term? with
          | some t =>
              Ticket.settleImpl p.ticket (.error (ticketErrorForTerminal t))
              publishTerminalExit env t
              retireWatchOf env.home
          | none =>
              let childCell ← (Task.Join.new : IO (Task.Join (Except IO.Error (Step β δ))))
              let childToken ← Task.Cancel.new
              let childHandle : Task.Task (Except IO.Error (Step β δ)) := ⟨childCell, childToken⟩
              let stepCancelled : IO.Error := .userError stepCancelledMessage
              let cancelChild : IO.Error → IO Unit := fun _ => do
                let _ ← Task.Task.cancel childHandle env.routePush (.error stepCancelled)
                pure ()
              Task.Join.onReady childCell env.laneCtx (fun r cbCtx => do
                let item : Task.Item :=
                  Task.Item.ofDeferred env.laneCtx (fun c => runLoop env (.childDone p r) c)
                let _ ← commitToLane env (some cbCtx) item
                pure ())
              let approved ← env.home.control.atomically do
                let c ← get
                match c.terminal with
                | some _ => return false
                | none =>
                    set { c with active := some { ticket := p.ticket, cancel := cancelChild } }
                    return true
              if !approved then
                let t? ← env.home.control.atomically do return (← get).terminal
                match t? with
                | some t =>
                    Ticket.settleImpl p.ticket (.error (ticketErrorForTerminal t))
                    publishTerminalExit env t
                    retireWatchOf env.home
                | none =>
                    Ticket.settleImpl p.ticket (.error (ticketErrorForTerminal .closed))
              else
                let childItem : Task.Item :=
                  Task.Item.ofIndexed (some childToken) (fun i => do
                    let childCtx : Task.Ctx := { env.laneCtx.rebind i with cancel := childToken }
                    (env.step env.stopTask p.a).step
                      (fun r ctx' => do
                        Task.settleCompleted childHandle ctx'.resume r)
                      childCtx)
                let ok ← commitToLane env (some ctx) childItem
                unless ok do
                    let active? ← env.home.control.atomically do
                      let c ← get
                      let c : Control β := c
                      match c.terminal with
                      | some _ => return none
                      | none =>
                          set { c with terminal := some .closed, active := (none : Option (Active β)) }
                          return c.active
                    match active? with
                    | some a => Ticket.settleImpl a.ticket (.error (ticketErrorForTerminal .closed))
                    | none => pure ()
                    closeAndSettleQueued env.home (ticketErrorForTerminal .closed)
                    publishExit env .closed
                    retireWatchOf env.home
  | .childDone p r =>
      match r with
      | .ok (.exit bval dval) =>
          let prior ← env.home.control.atomically do
            let c ← get
            let c : Control β := c
            match c.terminal with
            | some t => set { c with active := (none : Option (Active β)) }; return some t
            | none => set { c with terminal := some .done, active := (none : Option (Active β)) }; return none
          match prior with
          | some t =>
              Ticket.settleImpl p.ticket (.error (ticketErrorForTerminal t))
              publishTerminalExit env t
              retireWatchOf env.home
          | none =>
              Ticket.settleImpl p.ticket (.ok bval)
              closeAndSettleQueued env.home (ticketErrorForTerminal .done)
              publishExit env (.done dval)
              retireWatchOf env.home
      | .ok (.continue bval) =>
          let prior ← env.home.control.atomically do
            let c ← get
            let c : Control β := c
            match c.terminal with
            | some t => set { c with active := (none : Option (Active β)) }; return some t
            | none => set { c with active := (none : Option (Active β)) }; return none
          match prior with
          | some t =>
              Ticket.settleImpl p.ticket (.error (ticketErrorForTerminal t))
              publishTerminalExit env t
              retireWatchOf env.home
          | none =>
              Ticket.settleImpl p.ticket (.ok bval)
              let item : Task.Item := Task.Item.ofDeferred env.laneCtx (fun c => runLoop env .pump c)
              let _ ← commitToLane env (some ctx) item
              pure ()
      | .error cause =>
          let prior ← env.home.control.atomically do
            let c ← get
            let c : Control β := c
            match c.terminal with
            | some t => set { c with active := (none : Option (Active β)) }; return some t
            | none => set { c with terminal := some (.failed cause), active := (none : Option (Active β)) }; return none
          match prior with
          | some t =>
              Ticket.settleImpl p.ticket (.error (ticketErrorForTerminal t))
              publishTerminalExit env t
              retireWatchOf env.home
          | none =>
              Ticket.settleImpl p.ticket (.error cause)
              closeAndSettleQueued env.home (ticketErrorForTerminal (.failed cause))
              publishExit env (.failed cause)
              retireWatchOf env.home
  | .executorStop =>
      let (prior, active?) ← env.home.control.atomically do
        let c ← get
        let c : Control β := c
        match c.terminal with
        | some t =>
            set { c with active := (none : Option (Active β)) }
            return (some t, c.active)
        | none =>
            set { c with terminal := some .closed, active := (none : Option (Active β)) }
            return (none, c.active)
      match prior with
      | some t =>
          match active? with
          | some a => Ticket.settleImpl a.ticket (.error (ticketErrorForTerminal t))
          | none => pure ()
          publishTerminalExit env t
          retireWatchOf env.home
      | none =>
          match active? with
          | some a => Ticket.settleImpl a.ticket (.error (ticketErrorForTerminal .closed))
          | none => pure ()
          closeAndSettleQueued env.home (ticketErrorForTerminal .closed)
          publishExit env .closed
          retireWatchOf env.home

/-- The shared attach engine: claim the home's single attach slot, build the typed loop environment, register
the executor-close watcher, enqueue the loop root through the captured route, and return the attached lane. -/
private def attachWithRoute {α β δ : Type} (h : Home α β)
    (step : Task.Task Unit → α → Task.EAsync IO.Error (Step β δ))
    (route : LaneRoute) : Task.EAsync IO.Error (Lane δ) :=
  ⟨fun k ctx => do
    let impl := Home.toImpl h
    let claimed ← impl.control.atomically do
      let c ← get
      if c.attached then return false
      else
        set { c with attached := true }
        return true
    if !claimed then
      k (.error (.userError attachAlreadyAttachedMessage)) ctx
    else
      let exitCell ← (Task.Join.new : IO (Task.Join (Exit δ)))
      let stopCell ← (Task.Join.new : IO (Task.Join Unit))
      let stopToken ← Task.Cancel.new
      let stopTask : Task.Task Unit := ⟨stopCell, stopToken⟩
      let loopToken ← Task.Cancel.new
      let laneCtx : Task.Ctx := { ctx with cancel := loopToken }
      let routePush : Task.Item → BaseIO Unit := fun item => do
        match ← route.dispatch item with
        | .accepted => pure ()
        | .refused => route.fallback item
      let publishCancelled : IO.Error → IO Unit := fun reason => do
        let _ ← Task.Join.resolveFirst? exitCell routePush (.cancelled reason)
        pure ()
      let env : LoopEnv α β δ := {
        home := impl, route := route, routePush := routePush,
        laneCtx := laneCtx, exitCell := exitCell, stopTask := stopTask, step := step }
      impl.control.atomically do
        let c ← get
        set { c with stopTask := some stopTask, stopPush := some routePush,
                     publishCancelled := some publishCancelled }
      let termAfterSetup ← impl.control.atomically do return (← get).terminal
      let lane : Lane δ := Lane.ofImpl ⟨exitCell⟩
      match termAfterSetup with
      | some t =>
          let _ ← Task.Task.cancel stopTask routePush ()
          match t with
          | .cancelled reason => publishCancelled reason
          | .closed => publishExit env .closed
          | .failed cause => publishExit env (.failed cause)
          | .done => pure ()
          retireWatchOf impl
          k (.ok lane) ctx
      | none =>
          let stopItem : Task.Item :=
            Task.Item.ofDeferred laneCtx (fun c => runLoop env .executorStop c)
          match ← route.registerOp stopItem with
          | none =>
              let prior ← impl.control.atomically do
                let c ← get
                match c.terminal with
                | some t => return some t
                | none => set { c with terminal := some .closed }; return none
              match prior with
              | some t =>
                  match t with
                  | .cancelled reason => publishCancelled reason
                  | .closed => publishExit env .closed
                  | .failed cause => publishExit env (.failed cause)
                  | .done => pure ()
              | none =>
                  closeAndSettleQueued impl (ticketErrorForTerminal .closed)
                  publishExit env .closed
              retireWatchOf impl
              k (.ok lane) ctx
          | some watchId =>
              let retire : IO Unit := route.cancelOp watchId
              impl.control.atomically do
                let c ← get
                set { c with retireWatch := some retire }
              let rootItem : Task.Item :=
                Task.Item.ofDeferred laneCtx (fun c => runLoop env .pump c)
              match ← route.dispatch rootItem with
              | .accepted => k (.ok lane) ctx
              | .refused =>
                  let prior ← impl.control.atomically do
                    let c ← get
                    match c.terminal with
                    | some t => return some t
                    | none => set { c with terminal := some .closed }; return none
                  match prior with
                  | some t =>
                      match t with
                      | .cancelled reason => publishCancelled reason
                      | .closed => publishExit env .closed
                      | .failed cause => publishExit env (.failed cause)
                      | .done => pure ()
                  | none =>
                      closeAndSettleQueued impl (ticketErrorForTerminal .closed)
                      publishExit env .closed
                  retireWatchOf impl
                  k (.ok lane) ctx⟩

/-- **Attach one loop to a home on the calling step's captured owner lane.** The calling step must carry the
opaque current firing identity, an owner-stop capability matching it, the runtime's registered-lane check, and
the recorded owner-wake route; otherwise the call is refused with a typed error naming `ParkedLane.attach` and
nothing is started or consumed. The single attach slot is then claimed; a second attach is refused. The loop's
root is enqueued on the captured lane through its owner route; if that admission is refused, queued tickets are
settled closed, the home is marked closed, and the returned lane is already `.closed`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def attach {α β δ : Type} (h : Home α β)
    (step : Task.Task Unit → α → Task.EAsync IO.Error (Step β δ)) :
    Task.EAsync IO.Error (Lane δ) :=
  ⟨fun k ctx => do
    let fail (msg : String) : IO Unit := k (.error (.userError msg)) ctx
    match ctx.ownerStop with
    | none => fail attachNoOwnerStopMessage
    | some cap =>
      match ← ctx.matchesCurrentOwnerStop cap with
      | some true =>
        match ctx.currentOwnerLane?, ctx.ownerWake with
        | some (_, worker), some table =>
            let route : LaneRoute :=
              { dispatch := fun it => table worker it
                fallback := ctx.resumeShared
                registerOp := Sched.Executor.OwnerStop.register cap
                commitOp := Sched.Executor.OwnerStop.commit cap
                commitOwnerOp := Sched.Executor.OwnerStop.commitOwner cap
                cancelOp := fun id => Sched.Executor.OwnerStop.cancel cap id
                ownerOrigin := fun origin? => do
                  match origin? with
                  | some c =>
                    match ← c.matchesCurrentOwnerStop cap with
                    | some true => pure true
                    | _ => pure false
                  | none => pure false }
            (attachWithRoute h step route).step k ctx
        | _, _ => fail attachNoIdentityMessage
      | _ => fail attachNotOwnerLaneMessage⟩

end ParkedLane

namespace Pinned

/-- **Attach one parked-lane loop on the connection owner's carrier from a pinned body.** Captures the same
immutable lane identity from `PinnedEnv` — owner worker, executor token, foreign-safe pinned-lane dispatch, and
the captured owner-stop registration/commit/cancel verbs — and refuses a firing lane that is absent or not the
`PinnedEnv` owner through the pinned error channel. The loop runs the same engine as `ParkedLane.attach`; no
`Pinned` monad lift of `Task.EAsync` is added.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def attachLane {α β δ : Type} (h : ParkedLane.Home α β)
    (step : Task.Task Unit → α → Task.EAsync IO.Error (ParkedLane.Step β δ)) :
    Pinned (ParkedLane.Lane δ) :=
  Pinned.ofRun fun env => do
    let lane? ← Task.EAsync.ofAsync stepOwnerLane?
    if laneOwns lane? env.executorToken env.owner then
      let route : ParkedLane.LaneRoute :=
        { dispatch := fun it => env.pinnedPush env.owner it
          fallback := env.cleanupPush
          registerOp := env.onStopItem
          commitOp := env.commitStop
          commitOwnerOp := env.commitStopOwner
          cancelOp := env.cancelStop
          -- PinnedEnv exposes no OwnerStop capability for an origin check, so every Pinned-route commit
          -- uses the foreign-safe commit `env.commitStop` with readiness/wake; off-lane sub-completions
          -- (a child completion callback fired on the resolver's lane) must wake the captured lane, and the
          -- owner-only no-wake commit is only for proven owner origin.
          ownerOrigin := fun _ => pure false }
      ParkedLane.attachWithRoute h step route
    else
      throw (laneRefusal "Pinned.attachLane" lane? env.owner)

end Pinned

/-! ## Per-worker ownership binding, owner sessions and chosen-worker stream jobs -/

/-- Diagnostic for an operation refused because its bound executor's home lane has stopped admitting work. -/
def workerBindingStoppedMessage : String :=
  "WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop"

/-- Diagnostic for a step that is not firing on the binding's exact executor worker owner lane. -/
def workerBindingForeignLaneMessage (what : String) : String :=
  s!"{what}: the calling step is not firing on the binding's exact worker owner lane, or the calling thread is not registered as that lane; run it from the bound worker's owner lane or capture a binding with WorkerBinding.current"

/-- Diagnostic for a new work request refused after the owner session closed admission. -/
def ownerSessionClosedMessage (what : String) : String :=
  s!"{what}: the owner session closed admission, so no new step was admitted; submit the step before OwnerSession.close or before the bound executor stops, and let accepted steps drain on the owner lane"

/-- Diagnostic for a new job refused after the stream job owner closed admission. -/
def streamJobOwnerClosedMessage (what : String) : String :=
  s!"{what}: the stream job owner closed admission, so no new job was admitted; submit the job before StreamJobOwner.close or before the chosen worker's executor stops, and let accepted jobs drain on that worker"

private structure WorkerBindingImpl where
  worker : Nat
  token : Sched.Executor.OwnerToken
  routeAt : Nat → Task.Item → BaseIO Unit
  homePush : Task.Item → BaseIO Unit
  homeAdmission : Task.Item → BaseIO Sched.Executor.PinnedAdmission
  ownerWakeAt : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission
  ownerStopAt : Nat → Sched.Executor.OwnerStop Task.Item
  stopCap : Sched.Executor.OwnerStop Task.Item
  ownerIdentities : Nat → Option Sched.Executor.WorkerId
  lifecycle : Option Sched.TaskLifecycle
  stopped : IO Bool

private def workerBindingImplFor {cap : Nat} (e : Executor cap) (worker : Nat) :
    WorkerBindingImpl where
  worker := worker
  token := Sched.Executor.ownerToken e
  routeAt := fun n it => (e.route n).enqueue it
  homePush := fun it => Sched.Executor.pushHome e worker (Task.Item.sendable it).val
  homeAdmission := fun it =>
    Sched.Executor.tryPushHomeRaw e worker (Task.Item.sendable it).val
  ownerWakeAt := fun n it =>
    LeanIn.Runtime.ownerLanePush e n it
  ownerStopAt := fun i => Sched.Executor.ownerStop e (Sched.Executor.workerId e i)
  stopCap := Sched.Executor.ownerStop e (Sched.Executor.workerId e worker)
  ownerIdentities := LeanIn.Runtime.ownerIdentities e
  lifecycle := e.taskLifecycle?
  stopped := e.isStopping

/-- Build the bound worker's root context at firing index `i`. `localCtx` is the submitting step's
ambient `Local`; it defaults to `{}` for context-less callers such as `StreamJobOwner.start`. -/
private def bindingRootCtx (impl : WorkerBindingImpl) (cancel : Task.Cancel) (i : Nat)
    (localCtx : LeanIn.Task.Local := {}) : Task.Ctx :=
  Task.Ctx.at cancel impl.routeAt impl.homePush impl.ownerWakeAt impl.token localCtx
    i (some impl.homeAdmission) (some (impl.ownerStopAt i)) impl.ownerIdentities impl.lifecycle

private def bindingOwnsCtx (impl : WorkerBindingImpl) (ctx : Task.Ctx) : BaseIO Bool := do
  match ctx.currentOwnerLane? with
  | some (laneToken, laneWorker) =>
      if Sched.Executor.OwnerToken.same laneToken impl.token && laneWorker == impl.worker then
        match ← ctx.matchesCurrentOwnerStop impl.stopCap with
        | some true => pure true
        | _ => pure false
      else pure false
  | none => pure false

private structure WorkerBindingSpec where
  ty : Type
  ofImpl : WorkerBindingImpl → ty
  toImpl : ty → WorkerBindingImpl

private def workerBindingSpecImpl : WorkerBindingSpec where
  ty := WorkerBindingImpl
  ofImpl := id
  toImpl := id

private opaque workerBindingSpec : WorkerBindingSpec := workerBindingSpecImpl

/-- **An exact per-worker ownership capability.** A `WorkerBinding` names one exact executor worker lane,
including the accepting carrier of a carrier-group or pinned handler, without modulo normalization or a worker-0
fallback. Its representation is private, so a holder can pass it to binding, session and stream-job operations
but cannot read or forge its executor token, routes or state. -/
def WorkerBinding : Type := workerBindingSpec.ty

private def WorkerBinding.ofImpl (impl : WorkerBindingImpl) : WorkerBinding :=
  workerBindingSpec.ofImpl impl

private def WorkerBinding.toImpl (w : WorkerBinding) : WorkerBindingImpl :=
  workerBindingSpec.toImpl w

namespace WorkerBinding

/-- **Bind one exact in-range worker of an executor.** `worker >= e.workerCount` is refused with
`.invalidWorker` before any allocation and without modulo normalization; a stopping executor is refused with
`.stoppedLane`. An explicit executor and worker authorize the target for an off-lane caller, exactly as
`Runtime.Spawn.spawnOn` does.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def forWorker {cap : Nat} (e : Executor cap) (worker : Nat) :
    IO (Except WorkerPlacementRefusal WorkerBinding) := do
  if worker >= Sched.Executor.workerCount e then
    return .error .invalidWorker
  if ← e.isStopping then
    return .error .stoppedLane
  return .ok (WorkerBinding.ofImpl (workerBindingImplFor e worker))

/-- **Capture the calling step's exact owner lane as a binding.** The step's current owner-lane identity must
name the supplied executor's token and a normalized worker index in range, and the calling thread must be
registered by the runtime as exactly that lane; absent identity, another executor, an out-of-range or wrong
worker, or an unregistered thread returns `.foreignWorker`. A matching lane on a stopping executor returns
`.stoppedLane`; otherwise it returns a binding for that exact worker, with no worker-0 fallback.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def current {cap : Nat} (e : Executor cap) :
    Task.Async (Except WorkerPlacementRefusal WorkerBinding) :=
  ⟨fun k ctx => do
    let token := Sched.Executor.ownerToken e
    let outcome : Except WorkerPlacementRefusal WorkerBinding ←
      match ctx.currentOwnerLane? with
      | none => pure (.error .foreignWorker)
      | some (laneToken, laneWorker) =>
          if !Sched.Executor.OwnerToken.same laneToken token then
            pure (.error .foreignWorker)
          else if laneWorker >= Sched.Executor.workerCount e then
            pure (.error .foreignWorker)
          else
            let cap := Sched.Executor.ownerStop e (Sched.Executor.workerId e laneWorker)
            match ← Sched.Executor.OwnerStop.firesOnRegisteredLane? cap with
            | some true =>
                if ← e.isStopping then
                  pure (.error .stoppedLane)
                else
                  pure (.ok (WorkerBinding.ofImpl (workerBindingImplFor e laneWorker)))
            | _ => pure (.error .foreignWorker)
    k outcome ctx⟩

/-- The binding's exact worker index. A pure read-only observation. -/
def worker (b : @& WorkerBinding) : Nat :=
  (WorkerBinding.toImpl b).worker

/-- **Whether the current firing identity is this binding's exact executor worker and registered owner lane.**
A read-only observation with no state mutation.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def ownsCurrent (b : @& WorkerBinding) : Task.Async Bool :=
  let impl := WorkerBinding.toImpl b
  ⟨fun k ctx => do
    let owns ← bindingOwnsCtx impl ctx
    k owns ctx⟩

/-- **Require that the current firing identity is this binding's exact owner lane.** A no-op on the exact
registered owner lane; `.stoppedLane` when the bound executor is stopping; `.foreignWorker` from any other or
absent lane, without running a body.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def requireCurrent (b : WorkerBinding) :
    Task.Async (Except WorkerPlacementRefusal Unit) :=
  let impl := WorkerBinding.toImpl b
  ⟨fun k ctx => do
    if ← bindingOwnsCtx impl ctx then
      if ← impl.stopped then
        k (.error .stoppedLane) ctx
      else
        k (.ok ()) ctx
    else
      k (.error .foreignWorker) ctx⟩

/-- **Run an existing computation rooted on the bound worker's home lane.** The root item is enqueued through the
worker's home admission with the same root/context/home-push protocol as `Runtime.Spawn.spawnOn`: the first
step, child tasks and continuations carry the submitting step's ambient `Local` (`ctx.«local»`) and that
worker's home routes, and a mismatched or manual firing names its own firing index rather than forging the bound
worker. A refused admission returns `.stoppedLane`
before enqueuing and runs no body; accepted work drains on stop.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def run {α : Type} (b : WorkerBinding) (a : Task.Async α) :
    Task.Async (Except WorkerPlacementRefusal α) :=
  let impl := WorkerBinding.toImpl b
  ⟨fun k ctx => do
    if ← impl.stopped then
      k (.error .stoppedLane) ctx
    else
      let cell : Task.Join (Except WorkerPlacementRefusal α) ← Task.Join.new
      let cancel : Task.Cancel ← Task.Cancel.new
      let item : Task.Item :=
        Task.Item.ofIndexed (some cancel) (fun i => do
          let rootCtx := bindingRootCtx impl cancel i ctx.«local»
          a.step (fun v ctx' => do
            let _ ← Task.Join.resolveFirst? cell ctx'.resume (.ok v)
            pure ()) rootCtx)
      match ← impl.homeAdmission item with
      | .accepted => Task.Join.onReady cell ctx k
      | .refused => k (.error .stoppedLane) ctx⟩

end WorkerBinding

private structure OwnerSessionPending (σ : Type) where
  id : Nat
  run : σ → Task.Async (σ × (Task.Ctx → IO Unit))
  failStopped : Task.Ctx → IO Unit

private structure OwnerSessionControl (σ : Type) where
  nextId : Nat := 0
  closed : Bool := false
  running : Option Nat := none
  pending : List (OwnerSessionPending σ) := []

private structure OwnerSessionImpl (σ : Type) where
  binding : WorkerBindingImpl
  state : IO.Ref σ
  control : Std.Mutex (OwnerSessionControl σ)

private structure OwnerSessionSpec (σ : Type) where
  ty : Type
  ofImpl : OwnerSessionImpl σ → ty
  toImpl : ty → OwnerSessionImpl σ

private def ownerSessionSpecImpl (σ : Type) : OwnerSessionSpec σ where
  ty := OwnerSessionImpl σ
  ofImpl := id
  toImpl := id

private opaque ownerSessionSpec (σ : Type) : OwnerSessionSpec σ := ownerSessionSpecImpl σ

/-- **An owner-lane client actor/session state bound to one `WorkerBinding`.** All state mutation and user
functions execute on the bound worker's owner lane; a short control lock serializes admission and ordered step
submission. Its representation is private, so a holder can submit steps, close admission and observe closure but
cannot read or mutate the state off the owner lane. -/
def OwnerSession (σ : Type) : Type := (ownerSessionSpec σ).ty

private def OwnerSession.ofImpl {σ : Type} (impl : OwnerSessionImpl σ) : OwnerSession σ :=
  (ownerSessionSpec σ).ofImpl impl

private def OwnerSession.toImpl {σ : Type} (s : OwnerSession σ) : OwnerSessionImpl σ :=
  (ownerSessionSpec σ).toImpl s

namespace OwnerSession

private def makeRequest {σ α : Type} (f : σ → Task.Async (α × σ))
    (cell : Task.Join (Except WorkerPlacementRefusal α)) (id : Nat) :
    OwnerSessionPending σ :=
  let failStopped : Task.Ctx → IO Unit := fun ctx => do
    let _ ← Task.Join.resolveFirst? cell ctx.resume
      (.error (.stoppedLane : WorkerPlacementRefusal))
    pure ()
  { id := id
    run := fun st => do
      let (a, st') ← f st
      let resolve : Task.Ctx → IO Unit := fun ctx => do
        let _ ← Task.Join.resolveFirst? cell ctx.resume (.ok a)
        pure ()
      pure (st', resolve)
    failStopped := failStopped }

private def setClosed {σ : Type} (impl : OwnerSessionImpl σ) : IO Unit :=
  impl.control.atomically do
    let c ← get
    if c.closed then
      pure ()
    else
      set { c with closed := true }

private def popNext {σ : Type} (impl : OwnerSessionImpl σ) (finishedId : Nat) :
    IO (Option (OwnerSessionPending σ)) :=
  impl.control.atomically do
    let c ← get
    let c :=
      match c.running with
      | some id => if id == finishedId then { c with running := none } else c
      | none => c
    match c.pending with
    | [] =>
        set c
        return none
    | nextReq :: rest =>
        set { c with running := some nextReq.id, pending := rest }
        return (some nextReq)

private partial def executeRequest {σ : Type} (impl : OwnerSessionImpl σ)
    (req : OwnerSessionPending σ) (ctx : Task.Ctx) : IO Unit := do
  let cap := impl.binding.stopCap
  let advance : Task.Ctx → IO Unit := fun laneCtx => do
    let next? ← OwnerSession.popNext impl req.id
    match next? with
    | some nextReq => OwnerSession.executeRequest impl nextReq laneCtx
    | none => pure ()
  let closedItem : Task.Item :=
    Task.Item.ofIndexed none (fun i => do
      let laneCtx := ctx.rebind i
      req.failStopped laneCtx
      advance laneCtx)
  match ← Sched.Executor.OwnerStop.registerStrict cap closedItem with
  | none =>
      req.failStopped ctx
      advance ctx
  | some stopId =>
      let st ← impl.state.get
      (req.run st).step (fun result ctx' => do
        let (st', resolve) := result
        let resultItem : Task.Item :=
          Task.Item.ofIndexed none (fun i => do
            let laneCtx := ctx'.rebind i
            impl.state.set st'
            resolve laneCtx
            advance laneCtx)
        let _ ← Sched.Executor.OwnerStop.commitOwner cap stopId resultItem
        pure ()) ctx

private def kick {σ : Type} (impl : OwnerSessionImpl σ) (ctx : Task.Ctx) : IO Unit := do
  let next? : Option (OwnerSessionPending σ) ← impl.control.atomically do
    let c ← get
    match c.running with
    | some _ => return none
    | none =>
        match c.pending with
        | [] => return none
        | req :: rest =>
            set { c with running := some req.id, pending := rest }
            return (some req)
  match next? with
  | some req => executeRequest impl req ctx
  | none => pure ()

/-- **Create a closed-refusing owner session for a bound worker.** Refuses `.stoppedLane` when the bound
executor or lane has already stopped; no session state runs off the owner lane. The stop watcher closes
admission gracefully when the executor stops, leaving accepted steps drainable.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def new {σ : Type} (b : WorkerBinding) (initial : σ) :
    IO (Except WorkerPlacementRefusal (OwnerSession σ)) := do
  let bimpl := WorkerBinding.toImpl b
  if ← bimpl.stopped then
    return .error .stoppedLane
  let state ← IO.mkRef initial
  let control ← Std.Mutex.new ({} : OwnerSessionControl σ)
  let impl : OwnerSessionImpl σ := { binding := bimpl, state := state, control := control }
  let stopItem : Task.Item := Task.Item.ofAction (OwnerSession.setClosed impl)
  match ← Sched.Executor.OwnerStop.register bimpl.stopCap stopItem with
  | none => return .error .stoppedLane
  | some stopId =>
      if ← bimpl.stopped then
        Sched.Executor.OwnerStop.cancel bimpl.stopCap stopId
        return .error .stoppedLane
      return .ok (OwnerSession.ofImpl impl)

/-- **Submit one stateful step onto the session's owner lane from any lane.** The step is admitted in FIFO order;
a refused admission (closed session or stopped lane) returns `.stoppedLane` and runs `f` zero times. Accepted
steps run on the bound worker's owner lane, install the returned state there and drain after close/stop; the
kicked root context carries the submitting step's ambient `Local` (`ctx.«local»`).
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def step {σ α : Type} (s : OwnerSession σ) (f : σ → Task.Async (α × σ)) :
    Task.Async (Except WorkerPlacementRefusal α) :=
  let impl := OwnerSession.toImpl s
  ⟨fun k ctx => do
    let cell : Task.Join (Except WorkerPlacementRefusal α) ← Task.Join.new
    let cancel : Task.Cancel ← Task.Cancel.new
    let admitted : Except WorkerPlacementRefusal Unit ← impl.control.atomically do
      let c ← get
      if c.closed then
        pure (.error .stoppedLane)
      else if ← liftM (impl.binding.stopped : IO Bool) then
        pure (.error .stoppedLane)
      else
        let id := c.nextId
        let req := OwnerSession.makeRequest f cell id
        set { c with nextId := id + 1, pending := c.pending ++ [req] }
        let kickItem : Task.Item :=
          Task.Item.ofIndexed (some cancel) (fun i => do
            let rootCtx := bindingRootCtx impl.binding cancel i ctx.«local»
            OwnerSession.kick impl rootCtx)
        match ← liftM (impl.binding.homeAdmission kickItem) with
        | .accepted => pure (.ok ())
        | .refused =>
            set c
            pure (.error .stoppedLane)
    match admitted with
    | .error reason => k (.error reason) ctx
    | .ok () => Task.Join.onReady cell ctx k⟩

/-- **Run one stateful step from the session's owner lane only.** Closed admission or a stopped executor returns
`.stoppedLane`; any other lane returns `.foreignWorker` without running `f`, mutating state or consuming a state
update. On the bound owner lane the step is serialized in FIFO order with accepted steps and commits the returned
state on that lane.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def stepOnOwner {σ α : Type} (s : OwnerSession σ) (f : σ → Task.Async (α × σ)) :
    Task.Async (Except WorkerPlacementRefusal α) :=
  let impl := OwnerSession.toImpl s
  ⟨fun k ctx => do
    let closedNow ← impl.control.atomically do
      let c ← get
      return c.closed
    if closedNow || (← impl.binding.stopped) then
      k (.error .stoppedLane) ctx
    else if !(← bindingOwnsCtx impl.binding ctx) then
      k (.error .foreignWorker) ctx
    else
      let cell : Task.Join (Except WorkerPlacementRefusal α) ← Task.Join.new
      let admitted : Except WorkerPlacementRefusal (Option (OwnerSessionPending σ)) ←
        impl.control.atomically do
          let c ← get
          if c.closed || (← liftM (impl.binding.stopped : IO Bool)) then
            pure (.error .stoppedLane)
          else
            let id := c.nextId
            let req := OwnerSession.makeRequest f cell id
            let c := { c with nextId := id + 1, pending := c.pending ++ [req] }
            match c.running with
            | some _ =>
                set c
                pure (.ok none)
            | none =>
                match c.pending with
                | [] => pure (.ok none)
                | head :: rest =>
                    set { c with running := some head.id, pending := rest }
                    pure (.ok (some head))
      match admitted with
      | .error reason => k (.error reason) ctx
      | .ok none => Task.Join.onReady cell ctx k
      | .ok (some req) =>
          OwnerSession.executeRequest impl req ctx
          Task.Join.onReady cell ctx k⟩

/-- The session's bound worker index. A pure read-only observation. -/
def worker {σ : Type} (s : @& OwnerSession σ) : Nat :=
  (OwnerSession.toImpl s).binding.worker

/-- **Close admission gracefully, idempotently.** Later `step`/`stepOnOwner` calls are refused with `.stoppedLane`;
already accepted steps remain ordered and runnable to completion on the owner lane.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close {σ : Type} (s : OwnerSession σ) : IO Unit :=
  OwnerSession.setClosed (OwnerSession.toImpl s)

/-- **Whether the session has closed admission.** A read-only closure observation that does not touch the
session state.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def isClosed? {σ : Type} (s : @& OwnerSession σ) : IO Bool := do
  let impl := OwnerSession.toImpl s
  let closed ← impl.control.atomically do
    let c ← get
    return c.closed
  if closed then
    return true
  else
    impl.binding.stopped

end OwnerSession

private inductive StreamJobLoopMode where
  | awaitWork
  | drain

private structure StreamJobOwnerImpl (α β : Type) where
  binding : WorkerBindingImpl
  mailbox : StreamMailbox α β
  doneCell : Task.Join (Except IO.Error Unit)
  errorRef : Std.Mutex (Option IO.Error)

private structure StreamJobOwnerSpec (α β : Type) where
  ty : Type
  ofImpl : StreamJobOwnerImpl α β → ty
  toImpl : ty → StreamJobOwnerImpl α β

private def streamJobOwnerSpecImpl (α β : Type) : StreamJobOwnerSpec α β where
  ty := StreamJobOwnerImpl α β
  ofImpl := id
  toImpl := id

private opaque streamJobOwnerSpec (α β : Type) : StreamJobOwnerSpec α β :=
  streamJobOwnerSpecImpl α β

/-- **An opaque chosen-worker stream-job owner.** It composes one `StreamMailbox α β` with an owner drain loop
bound to an exact `WorkerBinding`'s worker; its mailbox, rows, completion cell and error state are private, so a
holder can submit, await completion, close or cancel but cannot construct or inspect the loop. -/
def StreamJobOwner (α β : Type) : Type := (streamJobOwnerSpec α β).ty

private def StreamJobOwner.ofImpl {α β : Type} (impl : StreamJobOwnerImpl α β) :
    StreamJobOwner α β := (streamJobOwnerSpec α β).ofImpl impl

private def StreamJobOwner.toImpl {α β : Type} (s : StreamJobOwner α β) :
    StreamJobOwnerImpl α β := (streamJobOwnerSpec α β).toImpl s

private def streamJobOwnerRecordError {α β : Type} (impl : StreamJobOwnerImpl α β) (err : IO.Error) :
    IO Unit :=
  impl.errorRef.atomically do
    let cur ← get
    match cur with
    | none => set (some err)
    | some _ => pure ()

private def streamJobOwnerFinish {α β : Type} (impl : StreamJobOwnerImpl α β) (ctx : Task.Ctx) :
    IO Unit := do
  let err? : Option IO.Error ← impl.errorRef.atomically do
    let cur ← get
    return cur
  let outcome : Except IO.Error Unit :=
    match err? with
    | some err => .error err
    | none => .ok ()
  let _ ← Task.Join.resolveFirst? impl.doneCell ctx.resume outcome
  pure ()

private def streamJobOwnerFinalize {α β : Type} (impl : StreamJobOwnerImpl α β)
    (completed : Std.Mutex Bool) (job : StreamMailbox.Job α β)
    (result : Except IO.Error β) (recordFailure : Bool) : IO Unit := do
  let won : Bool ← completed.atomically do
    let done ← get
    if done then
      return false
    else
      set true
      return true
  if won then
    let _ ← StreamMailbox.Job.complete job result
    let _ ← StreamMailbox.settle impl.mailbox 1
    pure ()
  if recordFailure then
    match result with
    | .error err => streamJobOwnerRecordError impl err
    | .ok _ => pure ()

private partial def streamJobOwnerProcess {α β : Type} (impl : StreamJobOwnerImpl α β)
    (handle : StreamMailbox.Job α β → Task.Async (Except IO.Error β))
    (jobs : List (StreamMailbox.Job α β)) (next : Task.Ctx → IO Unit) (ctx : Task.Ctx) : IO Unit :=
  match jobs with
  | [] => next ctx
  | job :: rest => do
      let cap := impl.binding.stopCap
      let stoppedError : IO.Error := .userError workerBindingStoppedMessage
      let finalizeFlag ← Std.Mutex.new false
      let advanceOnce ← Std.Mutex.new false
      let advance : Task.Ctx → IO Unit := fun laneCtx => do
        let go : Bool ← advanceOnce.atomically do
          let done ← get
          if done then
            return false
          else
            set true
            return true
        if go then
          streamJobOwnerProcess impl handle rest next laneCtx
        else
          pure ()
      let jobStopItem : Task.Item :=
        Task.Item.ofIndexed none (fun i => do
          let laneCtx := ctx.rebind i
          streamJobOwnerFinalize impl finalizeFlag job (.error stoppedError) false
          advance laneCtx)
      match ← Sched.Executor.OwnerStop.registerStrict cap jobStopItem with
      | none =>
          streamJobOwnerFinalize impl finalizeFlag job (.error stoppedError) false
          advance ctx
      | some stopId =>
          let doneHandler : Except IO.Error β → Task.Ctx → IO Unit := fun result ctx' => do
            let resultItem : Task.Item :=
              Task.Item.ofIndexed none (fun i => do
                let laneCtx := ctx'.rebind i
                streamJobOwnerFinalize impl finalizeFlag job result true
                advance laneCtx)
            let admitted : Sched.Executor.PinnedAdmission ←
              Sched.Executor.OwnerStop.commitOwner cap stopId resultItem
            match admitted with
            | .accepted => pure ()
            | .refused =>
                streamJobOwnerFinalize impl finalizeFlag job result true
                pure ()
          try
            (handle job).step doneHandler ctx
          catch err =>
            Sched.Executor.OwnerStop.cancel cap stopId
            streamJobOwnerFinalize impl finalizeFlag job (.error err) true
            advance ctx

private partial def streamJobOwnerLoop {α β : Type} (mode : StreamJobLoopMode)
    (impl : StreamJobOwnerImpl α β)
    (handle : StreamMailbox.Job α β → Task.Async (Except IO.Error β))
    (ctx : Task.Ctx) : IO Unit := do
  try
    match mode with
    | .awaitWork =>
        if ← impl.binding.stopped then
          StreamMailbox.close impl.mailbox
          streamJobOwnerLoop .drain impl handle ctx
        else
          (StreamMailbox.awaitOwner impl.mailbox).step
            (fun ready ctx' => do
              match ready with
              | .work => streamJobOwnerLoop .drain impl handle ctx'
              | .sealed => streamJobOwnerLoop .drain impl handle ctx'
              | .closed => streamJobOwnerLoop .drain impl handle ctx')
            ctx
    | .drain =>
        match ← StreamMailbox.takeBatch impl.mailbox 32 with
        | .batch jobs =>
            streamJobOwnerProcess impl handle jobs
              (fun ctx' => streamJobOwnerLoop .drain impl handle ctx') ctx
        | .empty =>
            streamJobOwnerLoop .awaitWork impl handle ctx
        | .closed =>
            streamJobOwnerFinish impl ctx
  catch err =>
    streamJobOwnerRecordError impl err
    streamJobOwnerFinish impl ctx

namespace StreamJobOwner

/-- **Start a chosen-worker stream-job owner over an existing `StreamMailbox` contract.** Creates the mailbox
with the existing capacity validation (zero capacity keeps `StreamMailbox.new`'s typed `IO.Error.userError`),
attaches its strict owner wake to the binding's exact worker home-lane push with no shared fallback stored,
registers the binding's owner-stop hook to close admission gracefully on the owner lane, and enqueues the drain
loop on that worker. This IO entry has no submitting step context, so the drain loop's root context uses the
default empty `Local` (`{}`). A stopping binding or refused home admission cancels the mailbox and returns
`.stoppedLane` with no loop or job admitted.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def start {α β : Type} (b : WorkerBinding) (capacity : Nat)
    (handle : StreamMailbox.Job α β → Task.Async (Except IO.Error β)) :
    IO (Except WorkerPlacementRefusal (StreamJobOwner α β)) := do
  let bimpl := WorkerBinding.toImpl b
  let mb : StreamMailbox α β ← StreamMailbox.new (α := α) (β := β) capacity
  if ← bimpl.stopped then
    StreamMailbox.cancel mb
    return .error .stoppedLane
  let target : LaneHandoff.WakeTarget :=
    LaneHandoff.WakeTarget.owner bimpl.homeAdmission (fun _ => pure ())
  try
    StreamMailbox.attachOwner mb target
  catch err =>
    StreamMailbox.cancel mb
    throw err
  let doneCell : Task.Join (Except IO.Error Unit) ← Task.Join.new
  let errorRef ← Std.Mutex.new (none : Option IO.Error)
  let impl : StreamJobOwnerImpl α β :=
    { binding := bimpl, mailbox := mb, doneCell := doneCell, errorRef := errorRef }
  let stopItem : Task.Item := Task.Item.ofAction (StreamMailbox.close mb)
  match ← Sched.Executor.OwnerStop.register bimpl.stopCap stopItem with
  | none =>
      StreamMailbox.cancel mb
      return .error .stoppedLane
  | some stopId =>
      let cancelTok : Task.Cancel ← Task.Cancel.new
      let loopItem : Task.Item :=
        Task.Item.ofIndexed (some cancelTok) (fun i => do
          let rootCtx := bindingRootCtx bimpl cancelTok i
          streamJobOwnerLoop .awaitWork impl handle rootCtx)
      match ← bimpl.homeAdmission loopItem with
      | .accepted => return .ok (StreamJobOwner.ofImpl impl)
      | .refused =>
          Sched.Executor.OwnerStop.cancel bimpl.stopCap stopId
          StreamMailbox.cancel mb
          return .error .stoppedLane

/-- **Submit one stream job with parking on a full mailbox.** Delegates to `StreamMailbox.submit`; returns
`.submitted`, `.full` or `.closed` and keeps the exact ticket, full and closed semantics.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def submit {α β : Type} (s : StreamJobOwner α β) (payload : α) :
    Task.Async (StreamMailbox.SubmitResult β) :=
  StreamMailbox.submit (StreamJobOwner.toImpl s).mailbox payload

/-- **Try to submit one stream job without parking.** Delegates to `StreamMailbox.trySubmit`, returning
`.submitted`, `.full` or `.closed`.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def trySubmit {α β : Type} (s : StreamJobOwner α β) (payload : α) :
    IO (StreamMailbox.SubmitResult β) :=
  StreamMailbox.trySubmit (StreamJobOwner.toImpl s).mailbox payload

/-- **Await the owner loop's terminal settlement.** Resolves once the loop has drained all accepted jobs and
exited, or with the first handler or loop error; every observer sees the one terminal value.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def awaitDone {α β : Type} (s : StreamJobOwner α β) :
    Task.Async (Except IO.Error Unit) :=
  let impl := StreamJobOwner.toImpl s
  ⟨fun k ctx => Task.Join.onReady impl.doneCell ctx k⟩

/-- **Close admission gracefully.** Delegates to `StreamMailbox.close`/`sealData`: new jobs return `.closed`,
accepted jobs remain drainable and their tickets remain pending until the owner completes them.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def close {α β : Type} (s : StreamJobOwner α β) : IO Unit :=
  StreamMailbox.close (StreamJobOwner.toImpl s).mailbox

/-- **Cancel the stream job owner and settle unfinished tickets.** Delegates to the idempotent
`StreamMailbox.cancel`: destroys admission, settles every unfinished ticket first-wins with
`StreamMailbox.closedError`, wakes the owner lane, and lets an in-flight handler return with its late completion
refused first-wins.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def cancel {α β : Type} (s : StreamJobOwner α β) : IO Unit :=
  StreamMailbox.cancel (StreamJobOwner.toImpl s).mailbox

/-- The chosen worker index of this stream job owner. A pure read-only observation. -/
def worker {α β : Type} (s : @& StreamJobOwner α β) : Nat :=
  (StreamJobOwner.toImpl s).binding.worker

end StreamJobOwner

end LeanIn.Runtime

namespace LeanIn.Net.Unix

/-- **Owner-lane pinned peer credentials.** Requires the calling step's owner lane through the existing Pinned
guard before the query, so a foreign or unbound caller is refused through the Pinned `IO.Error` lane refusal
naming `PinnedConn.peerCredentials` and never receives credentials. On the owner lane, a stopped owner route or a
closed connection answers `.error (.unavailable "the connection is closed")`, and a live query returns the same
typed `Except PeerCredentialsError PeerCredentials` as `LeanIn.Net.Unix.peerCredentials` as a value: unavailable
and unsupported outcomes are values on the pinned channel, not thrown errors.
**Awaitability:** pinned — Pinned monad; not machine-awaitable (no Awaitable instance). -/
def pinnedPeerCredentials (pc : LeanIn.Runtime.PinnedConn) :
    LeanIn.Runtime.Pinned (Except PeerCredentialsError PeerCredentials) :=
  LeanIn.Runtime.Pinned.ofRun fun env =>
    ⟨fun k ctx => do
      (LeanIn.Runtime.PinnedConn.requireOwner pc "PinnedConn.peerCredentials").step (fun r ctx' => do
        match r with
        | .error e => k (.error e) ctx'
        | .ok () => do
            if !(← env.routeLive) || (← LeanIn.Runtime.PinnedConn.isClosed pc) then
              k (.ok (.error (.unavailable "the connection is closed"))) ctx'
            else
              (peerCredentials (LeanIn.Runtime.PinnedConn.raw pc)).step (fun outcome ctx'' =>
                k (.ok outcome) ctx'') ctx') ctx⟩

end LeanIn.Net.Unix

end
