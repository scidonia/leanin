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

**The explicit group route.** `serveGroupCarriers` gives each carrier a listener of its own. Worker `0`
performs one group-compatible bind on its own loop. Where the platform supports TCP SO_REUSEPORT, every other
worker binds the same port independently on its own loop. Where it does not, worker `0` alone owns the
listening socket and dispatches each accepted client to a registered worker loop by duplicating its POSIX
descriptor, which that loop's owner adopts as a connection; the other workers park accepts with no native
listener. The handoff is a POSIX-descriptor route, not a Windows fallback, and Windows is unsupported
(`scidonia/leanin#60`).

A connection is accepted on, and submits to, the loop that owns its listener; `Conn.acceptedLoopId?` reports
that loop per connection. With a count, one shared counter stops every sibling acceptor, each loop closes its
own listener, and every accepted body is drained before the group returns.

The pinned default keeps the connection on its carrier. Its accept loop and each body's first step are
enqueued on the accepting worker's owner-only pinned lane instead of the shared inject or a stealable ring, so
the accept chain and the handler's first step stay on the loop's owner. The connection's delivery route records
the accepting worker and both pinned verbs, installed before the body starts, so a socket completion is
enqueued for the accepting carrier and the owning loop is woken to take it: a raw completion the owning loop
drains takes the lane alone, an awaited one picks its verb from the registering step's recorded worker, and a
timeout fired on another thread takes the lane, the readiness bit and the broadcast. A sibling acceptor's abort
of another worker's accept takes that worker lane's foreign verb for the same reason. `serveGroupCarriersShared`
is the explicit shared counterpart: its bodies are spawned on the shared inject and nothing about them is
owner-pinned.
-/

end
