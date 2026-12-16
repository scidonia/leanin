module

public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Net

public section
/-!
# Serving on several carriers

The multi-carrier serving route lives in `LeanIn.Runtime.Net`, next to the pinned and shared boundary it
serves: the group route drives `Pinned` bodies with the file-private runner, and the shared helpers it needs
(`spawnShared`, `runCarriersWait`) are declared there so one module owns the route and its runner. This module
re-exports those declarations, so every `Runtime.*` name that used to be declared here keeps working for the
programmes that import `LeanIn.Runtime.Multi`.

**The ordinary shared accept loops.** `serveForeverShared` and `serveNJoinShared` keep their shape: an accepted
connection's body is spawned on the shared inject, so any carrier may take it. They install no delivery route,
so a group listener served through them is not owner-placed; the explicit owner-placed route is
`Runtime.serveGroupCarriers`, and `Runtime.serveGroupCarriersShared` is its shared counterpart.

**The explicit group route.** `serveGroupCarriers` gives each carrier a listener of its own. Worker `0` performs
one group-compatible bind on its own loop. Where the platform supports TCP SO_REUSEPORT, every other worker
binds the same port independently on its own loop. Where it does not, worker `0` alone owns the listening
socket and dispatches each accepted client to a registered worker loop by duplicating its POSIX descriptor,
which that loop's owner adopts as a connection; the other workers park accepts with no native listener. The
handoff is a POSIX-descriptor route, not a Windows fallback, and Windows is unsupported
(`scidonia/leanin#60`).

A connection is accepted on, and submits to, the loop that owns its listener; `Conn.acceptedLoopId?` reports
that loop per connection. With a count, one shared counter stops every sibling acceptor, each loop closes its
own listener. Both group APIs return the first handler's typed `IO.Error`; in the unbounded route, that error stops
accepting before another request is served. Both group APIs close through `LeanIn.Runtime.Drain` with
`Policy.settle`, awaiting each accepted body's actual terminal after connection close and counted cleanup and settling its ticket once before route return; a refused connection is closed with no body, and `serveGroupCarriersWithReport`/`serveGroupCarriersSharedWithReport` return the counted `Drain.Report`. The
pinned default keeps the
connection on its carrier: its accept loop and each body's first step are enqueued on the accepting worker's
owner-only pinned lane, and the connection's delivery route is installed before the body starts, so a socket
completion is enqueued for the accepting carrier and the owning loop is woken to take it.

**The ordinary route.** The listener is bound inside the program `runCarriersWait` runs, so the bind lands on a
carrier and that carrier's own shim context owns the listener and its accepted connections. `runCarriersWait`
starts `p` executor carriers for workers `0 … p-1`; each carrier adopts, drives and frees its own shim loop
context, so a timer or signal a step arms on that carrier is delivered by that carrier's loop. The program's
root goes on the shared inject and any free carrier takes it.
-/

namespace LeanIn.Runtime

/-- The accept loop with shared dispatch: an accepted connection is served through `Conn.serveBody` and
spawned on the shared inject. The loop itself stays on the carrier that ran its first step.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
partial def serveForeverShared (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let c ← Listener.accept l hooks
  let _ ← monadLift (spawnShared e (Conn.serveBody body c))
  serveForeverShared hooks e l body

/-- Serve exactly `n` connections with shared dispatch, then await all of them.
**Awaitability:** machine-op — await via Machine.awaitOp push; monadic via Task.Async.await. -/
def serveNJoinShared (hooks : Hooks) (e : Sched.Executor Task.Item cap) (l : Listener) (n : Nat)
    (body : Conn → Task.EAsync IO.Error Unit) : Task.EAsync IO.Error Unit := do
  let reg : Task.Registry (Except IO.Error Unit) ← monadLift (Task.Registry.new (α := Except IO.Error Unit))
  for _ in List.range n do
    let c ← Listener.accept l hooks
    let h ← monadLift (spawnShared e (Conn.serveBody body c))
    monadLift (Task.Registry.add reg h)
  Task.EAsync.ofAsync (Task.Registry.joinAll reg)

end LeanIn.Runtime
end
