# 02 — Pinning

Ordinary work is movable. A worker's ordinary queue is local, and a thief can take an item from another worker's
ring ([Executor:731–740](../../LeanIn/Sched/Executor.lean#L731-L740)).
Some work is not. A connection's socket, and the handler that drives it, belong to the carrier that accepted the
connection. Pinning is the choice to keep that work on its carrier and give it a lane no thief can reach
([pinned-conn:3–9](../pinned-conn.md#L3-L9),
[Executor:524–528](../../LeanIn/Sched/Executor.lean#L524-L528)).

## The owner-only lane

A worker's pinned lane is a second queue beside the ordinary ring. It is not the ordinary ring. An entry in the
lane never enters the ring, the LIFO slot, the shared inject, a flush, or a thief's reach; only the owner takes it
([Executor:274–276](../../LeanIn/Sched/Executor.lean#L274-L276)).
The shared inject is the other side: work any carrier may take
([Executor:19–25](../../LeanIn/Sched/Executor.lean#L19-L25)).

Delivery is still possible from another thread. The owner's own re-enqueue uses the owner-only push and touches
only the lane; a foreign delivery uses the foreign-safe push, which sets the worker's readiness bit and
broadcasts to a parked owner
([Executor:532–539](../../LeanIn/Sched/Executor.lean#L532-L539),
[544–564](../../LeanIn/Sched/Executor.lean#L544-L564)).
The entry remains in the same owner-only lane; the push differs, not the destination.

The lane is not a general change to the executor. Ordinary steal still takes from another worker's ring, and the
pinned lane is beside the ordinary queue rather than a replacement for it.

## Pinned computations and the accepted connection

A `Pinned` computation belongs to the carrier that owns its connection. Its representation is one runtime step
plus that connection's environment, and it is file-private: a consumer holds a `Pinned` token, composes it with
`Monad`/`MonadExcept`, and hands it back to a route in `Net.lean`. The only way across to the shared side is the
typed crossing; the only way to run arbitrary `IO` on the owner is `PinnedConn.awaitLeaf`
([Net:109–115](../../LeanIn/Runtime/Net.lean#L109-L115)).

`PinnedConn` is the accepted connection token: an opaque value with no public constructor or eliminator, so a
handler holds it and reaches the socket only through the pinned operations
([Net:306–338](../../LeanIn/Runtime/Net.lean#L306-L338)).
`Runtime.serveGroupCarriers` supplies it; its handler type is `PinnedConn → Pinned Unit`
([Net:1643–1647](../../LeanIn/Runtime/Net.lean#L1643-L1647)).
The accepted connection stays on the carrier that accepted it
([pinned-conn:27–46](../pinned-conn.md#L27-L46)).

The route records the owner worker, and `PinnedConn.requireOwner` checks only the known firing worker index
against that recorded owner before a connection-bound operation touches the socket; it does not compare executor
tokens ([Net:657–666](../../LeanIn/Runtime/Net.lean#L657-L666)).
The owner is a worker index, not an OS thread id, and the private pinned environment (`PinnedEnv`) also carries an
executor token for cleanup-context and routing identity — not as part of the `PinnedConn` guard
([Net:118–141](../../LeanIn/Runtime/Net.lean#L118-L141)).

`PinnedConn` is not `Conn`. `Runtime.serveShared` is the caller-owned route; its body is
`Conn → Shared (Except IO.Error Unit)`, and it does not yield a `PinnedConn`
([interface:544–562](../interface.md#L544-L562)).
The accepted `PinnedConn` route is the `serveGroupCarriers` body above.

## The outbound pinned client

`Tcp.PinnedClient` is the outbound counterpart. It is a distinct client-side handle over the same runtime
connection, pinned where its connect ran: the connect captures the registering step's owner route, native loop
and executor identity, registers on that loop, submits there, and publishes the connection's delivery route before
it returns ([Tcp:2303–2316](../../LeanIn/Net/Tcp.lean#L2303-L2316),
[2444–2457](../../LeanIn/Net/Tcp.lean#L2444-L2457)).

`Tcp.PinnedClient.requireOwner` compares the executor token and the worker index; a foreign step, or the same
worker index in another executor, is refused before any socket work
([2397–2404](../../LeanIn/Net/Tcp.lean#L2397-L2404)).
The handle is opaque, and `PinnedClient.connect` is its only producer
([Tcp:2375–2378](../../LeanIn/Net/Tcp.lean#L2375-L2378)).

## The pinned client's two keys

`Tcp.PinnedClient` uses two keys: the executor token plus the worker index, not the worker index alone. `Ctx`
carries the token, the worker, and `workerKnown`; the client's owner check reads the pair, because worker `0` of
one executor is not worker `0` of another
([Task/Basic:813–830](../../LeanIn/Task/Basic.lean#L813-L830),
[Executor:413–416](../../LeanIn/Sched/Executor.lean#L413-L416)).
The pair is scheduling metadata, not a capability: both fields are writable. It tells the route where the
operation claims to run; the client route still decides whether that is its owner.

## What pinning does not say

Pinning does not make all work owner-bound. The lane is separate; ordinary work still uses the ordinary queue,
and a thief still takes from another worker's ring.
It is also not a claim that the shared route has the same owner guarantee: `serveShared`'s body is a `Conn` body.

### From the systems side

Read the pinned lane as an owner-only run queue with a foreign wake path. The accepted handle checks its worker;
the outbound client is the one that also checks the executor token.

### From the Lean side

The Lean reading is two handles and two checks: `PinnedConn` checks the firing worker against its recorded owner,
while `Tcp.PinnedClient` checks the executor token and worker together. The client's extra key is what rejects the
same index in another executor.
