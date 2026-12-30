module

public import LeanIn.Net.Capability
public import LeanIn.Net.Pipe
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Net

public section
/-!
# Filesystem-path Unix-domain listeners and clients

This module adds the filesystem-namespace Unix-domain-socket route: `listener` binds a path and accepts
connections through the shared `LeanIn.Net.Listener` capability, and `connector` reaches a path through the
shared `LeanIn.Net.Connector` capability. Both endpoint types are the path's `ByteArray` bytes, and both
handles are the existing `Runtime.Conn`, so an accepted or connected socket is driven through
`LeanIn.Net.Pipe.connectedStream` and every read, write and close is the established runtime operation.

The listener and connector are the same capabilities an IP transport implements; only the endpoint
representation differs. That is why `sockName` reports the exact bytes the caller bound: a path listener
chooses nothing the caller did not name, so there is no ephemeral name to discover.

## What the route accepts

A path is the name of one entry in the filesystem namespace. The supported targets are the Linux targets this
repository builds. The route refuses, before any native submission, an empty path, a path containing a NUL
byte, and a path longer than 107 bytes: the non-`*2` `uv_pipe_bind`/`uv_pipe_connect` calls this route uses
truncate a name at the platform's `sun_path` capacity, which on Linux is 108 bytes including its terminating
NUL. 107 bytes is therefore the longest name that still names the entry the caller asked for, and a longer one
is refused rather than bound to a truncated name. Linux abstract names (the `@name` spelling) are unsupported:
they need the length-carrying `uv_pipe_bind2`/`uv_pipe_connect2` calls, while this route uses the plain calls
and its validation refuses the leading NUL that would express an abstract name. The capacity is Linux's; a
future non-Linux POSIX target needs its own cap, re-derived from that platform's `sun_path` and the calls it
offers.

The surface is POSIX `AF_UNIX` filesystem-path sockets. This repository has no Windows build target, and
`uv_pipe_t` means a Windows named pipe there rather than a filesystem path; that meaning is out of scope for
this route until `scidonia/leanin#60`, and no Windows or named-pipe semantics are promised. Abstract-namespace
names, descriptor passing and address properties remain outside this route. Peer credentials are exposed by
`peerCredentials` and `pinnedPeerCredentials`, which return the connected socket's fail-closed `SO_PEERCRED`
snapshot or a typed `PeerCredentialsError`; the accepted and connected handles still carry bytes, and no raw
descriptor, FFI handle or default identity is exposed.

## Binding and the path's lifetime

A bind never unlinks an existing path. If the name is already occupied, the bind fails and whatever occupies it
is left byte-for-byte untouched, because the name is the caller's until a bind succeeds. Once a bind succeeds
the listener owns the name: the queued native close removes the bound path only when it still resolves to the
identity the bind recorded, when the owner loop applies the close. `close` stays
queue-based like every other listener close and does not itself drain the loop. At the public `Runtime.runOn`
completion boundary, that driver's post-completion non-blocking iterations apply the queued close before
`runOn` returns, so when the entry still resolves to the recorded identity the pathname is absent there with
no additional drive. After a clean applied close, binding the same path again succeeds immediately: the
removal has already taken the path and retired the listening handle, so the new bind takes the fresh-bind path
with no stale-file refusal and no manual cleanup step.

The removal is by identity. The bind records the bound entry's identity observed with `stat` after the bind,
and the applied close unlinks the path only when the entry still resolves to that recorded identity. An entry
created or replaced at the name while the listener is still live is therefore left untouched when the close is
applied; a caller can rely on such a replacement entry being preserved. A missing entry is already cleaned,
and an entry that does not match the recorded identity, or cannot be stat'ed, is left alone.
-/

namespace LeanIn.Net.Unix

/-- Run one runtime `IO` action as this capability's failing computation. A listener bind or close reports its
refusal through the carrier's error channel, so an `IO.Error` it raises is delivered as the computation's
failure value rather than escaping the step as a thrown exception the caller's `try` cannot observe. -/
private def liftIOError {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  ⟨fun k ctx => do
    let r ← try
        pure (Except.ok (← act))
      catch e => pure (Except.error e)
    k r ctx⟩

private structure ListenerImpl where
  inner : Runtime.Listener
  path : ByteArray

/-- The operations behind a path listener, kept in a private spec so the public handle has no eliminator: a
caller can hold it and hand it back to the capability but cannot reach the runtime listener, or the private
placeholder its IP-address field carries, from outside this module. -/
private structure ListenerSpec where
  ty : Type
  ofImpl : ListenerImpl → ty
  toImpl : ty → ListenerImpl

private def listenerSpecImpl : ListenerSpec where
  ty := ListenerImpl
  ofImpl := id
  toImpl := id

private opaque listenerSpec : ListenerSpec := listenerSpecImpl

/-- **A listener bound by this route.** The shared runtime listener carries the accept and close operations;
the path the caller supplied is what `sockName` reports. The representation is private, so the runtime handle
and the placeholder address it has to store for an IP-shaped field are not exposed. -/
def Listener : Type := listenerSpec.ty

private def Listener.ofImpl (l : ListenerImpl) : Listener := listenerSpec.ofImpl l
private def Listener.toImpl (l : Listener) : ListenerImpl := listenerSpec.toImpl l

/-- **The `Listener` capability over filesystem-path endpoints.** `bind` validates the path and binds it on
the calling thread's carrier loop (or the default context when the thread owns no loop), `sockName` returns
the bound bytes unchanged, `accept` is the established runtime accept, and `close` is the queue-based listener
close whose applied native close removes the bound path when it still resolves to the bind's recorded
identity. -/
def listener : LeanIn.Net.Listener IO.Error Listener Runtime.Conn ByteArray where
  bind := fun path => do
    let inner ← liftIOError (Runtime.Io.startPipeListener path)
    return Listener.ofImpl ⟨inner, path⟩
  sockName := fun l => pure (Listener.toImpl l).path
  accept := fun l => Runtime.Io.accept (Listener.toImpl l).inner
  close := fun l => liftIOError (Runtime.Io.Listener.close (Listener.toImpl l).inner)

/-- **The `Connector` capability over filesystem-path endpoints.** `connect` validates the path and reaches it
on the calling thread's carrier loop (or the default context when the thread owns no loop), returning the
existing `Runtime.Conn`; a missing or refused path is reported as an `IO.Error` carrying libuv's status. -/
def connector : LeanIn.Net.Connector IO.Error Runtime.Conn ByteArray where
  connect := fun path => Runtime.Io.connectPipe path

/-- **Connect to a filesystem-path socket, born pinned on the calling thread's carrier.** The path-endpoint
pinned client beside `connector`: the path is validated before submission by `Runtime.connectPipePinned` with the
same empty-path, NUL-byte and 107-byte-cap refusals the route applies everywhere, and a thread that owns no
carrier loop is refused rather than falling back to the default context. The handle is the established
`Runtime.PinnedConn`, whose `recv`, `send`, `sendAll`, `shutdown`, `close`, `peerAddr` and `awaitLeaf`
operations all require the owner lane, so an operation attempted on another carrier is refused with the owner
error. The connection's delivery route is published before the connect returns, and a connection born pinned
refuses `Conn.servePinned` with the already-pinned refusal. The supplied executor names the owner lane the
connect is verified against and supplies the connection's liveness check. Failures are the runtime's typed
`ConnectFailure`: a deadline is `.timedOut`, a local validation, ownership or submission refusal is `.local`, and
a libuv cause is `.failed`.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def connectPinned (e : Runtime.Executor cap) (path : ByteArray) (timeoutMs : UInt32 := 10000) :
    Task.EAsync Runtime.Io.ConnectFailure Runtime.PinnedConn :=
  Runtime.connectPipePinned e path timeoutMs

/-- **Serve `n` connections from a path listener, each body pinned on the accepting carrier.** The
single-listener pinned serve for path endpoints beside `listener`: the listener is unwrapped to the runtime
listener and handed to `Runtime.servePinnedJoin`, which accepts the connections on worker `0`'s lane, installs
the accepting carrier's pinned delivery route before each body's first step, and runs each body as
`Runtime.PinnedConn → Runtime.Pinned Unit` on that carrier. Every body is awaited before the call returns, and a
body's connection is closed when the body finishes or fails. The listener must be bound on the calling driver's
own carrier loop; a connection constructed on a pinned owner route is refused by the same guards, and this route
does not close the listener.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def servePinned (e : Runtime.Executor cap) (hooks : Runtime.Hooks) (l : Listener) (n : Nat)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) : Task.EAsync IO.Error Unit :=
  Runtime.servePinnedJoin e hooks (Listener.toImpl l).inner n body

/-- **Serve one already-bound path listener on the caller's own carrier loop until stop, failure or a
connection bound.** The listener-generic long-lived route for path endpoints beside `listener`: the listener is
unwrapped to its runtime listener with the exact `ByteArray` path stored at bind, and
`Runtime.servePinnedListener` announces that path unchanged with the listener's route on the calling owner's
carrier loop. Each accepted connection's body runs as `Runtime.PinnedConn → Runtime.Pinned Unit` on the
accepting worker's owner lane with the shared close-on-return/failure lifetime; every admitted body is awaited
before the call returns. `count? = some n` admits at most `n` connections, `some 0` announces and returns
without accepting, and `none` accepts until failure or stop. The listener is closed once after the drain through
the shared route, so the bound path is unlinked only when it still resolves to the identity the bind recorded;
pre-start refusals announce and close nothing.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def servePinnedListener (lp : Runtime.Io.CarrierLoop) (e : Runtime.Executor cap)
    (hooks : Runtime.Hooks) (l : Listener) (count? : Option Nat)
    (announce : ByteArray → Runtime.ListenerRoute → IO Unit)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO (Except Runtime.PinnedServeFailure Unit) :=
  Runtime.servePinnedListener lp e hooks (Listener.toImpl l).inner count?
    (Listener.toImpl l).path announce body

end LeanIn.Net.Unix

end
