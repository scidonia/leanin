# 07 — Service

A `Service` is a request/response boundary. It accepts `Req` values, a `Handler` transforms an accepted request into `Res`, and `publish` sends the result. That is the boundary: request payloads and responses, not a TCP connection body ([Service:195-205](../../LeanIn/Async/Service.lean#L195-L205), [433-434](../../LeanIn/Async/Service.lean#L433-L434), [436-452](../../LeanIn/Async/Service.lean#L436-L452)). See "The TCP serving entry point" below; there is no adapter between it and a Service. `Service.new` builds one from a handler, a publication, a fault sink (`onFault : Fault ε → IO Unit`, called once with which of the two causes — a handler failure or a publication failure — produced it), the executor's inject and the dispatch channel's capacity; `accept` submits one request and returns the accepted entry or a refusal; `drain` stops accepting and waits for every outstanding unit. The sections below take those in turn.

Service separates framing raw TCP bytes into discrete request values from handling those requests. A connection's reader can frame and accept a request wherever it runs; the dispatcher can then run its handler on a different worker.

This is a narrow shape: one accepted payload goes to one handler, which produces at most one published result. Protocols with richer delivery semantics — for example, pattern-based routing where a message may go to multiple handlers — may need more than this shell provides ([docs/async-guide.md:482](../async-guide.md#L482)). A protocol implementation can use a different dispatch — for example, a request/reply pattern built with a `Channel` and a `Task.Join` cell ([03 — Synchronization](03-synchronization.md)) — or compose only parts of the Service.

## Admission

`accept` counts one outstanding unit in a `Task.Sync.WaitGroup` (see [03 — Synchronization](03-synchronization.md)) before it hands the request to the dispatch channel, so a request that is queued is outstanding work. The handoff is a non-parking send: a full dispatch queue reports `AcceptResult.full`, a draining service reports `AcceptResult.closed`, and both roll the unit back. Capacity is therefore the caller's backpressure, and no counted request is left unhanded. A successful accept also starts the dispatcher if it is not already running ([Service:427-432](../../LeanIn/Async/Service.lean#L427-L432), [400-415](../../LeanIn/Async/Service.lean#L400-L415)).

## Placement

Admission does not choose a carrier. The dispatcher spawns one handler machine per accepted request through the receiving step's local route, so a new entry's first step takes the dispatcher's LIFO slot. From there it can move: a later spawn may displace a slot occupant into that worker's ring, where a thief may take it, and a slot still occupied when its LIFO allowance expires is flushed to the shared inject, where any carrier's ordinary take may consume it. Neither path selects a worker, so the guarantee is best effort — no round-robin, no fairness, no N-on-N distribution (one entry per carrier), and no per-subscription order ([Service:38-45](../../LeanIn/Async/Service.lean#L38-L45), [350-355](../../LeanIn/Async/Service.lean#L350-L355)).

## Handler mode

A handler's input is written `Accepted (Request Req)`, not the bare `Req` of the opening: `Request Req` bundles the accepted payload together with the entry's stop handle, so a handler can observe cancellation alongside its data ([Service:80-85](../../LeanIn/Async/Service.lean#L80-L85)); `Accepted`'s constructor is private, so the only values a handler ever sees are ones `accept` minted for a request that actually passed admission — the WaitGroup counting above — rather than something downstream code could fabricate or substitute ([Service:87-91](../../LeanIn/Async/Service.lean#L87-L91)).

Three constructors share the `Handler` namespace, and they differ in where a continuation resumes, not in how an entry is admitted. `Handler.machine` takes a compiled machine's generated `run`, with the shell supplying the inject and the completion; its own continuations resume on whichever carrier completes the pending computation, which is the shared-resume path. `Handler.io` is the compatibility bridge: the `IO` action runs inside the entry's first step and blocks the carrier that fires it until it returns, so on the dispatcher's carrier no further handoff is taken until then and admission backs up behind the dispatch capacity; cancellation does not interrupt it. `Handler.machineLocal` builds a `LocalHandler` instead: the body receives the entry's `Local` capability, and awaiting through `Local.onOwner` puts its continuations back on the carrier that fired the first step, even when the pending computation completes elsewhere. That capability records the carrier that actually fired the entry, so it is continuation affinity and not an initial placement guarantee. `Service.newLocal` builds the affine handler into a separate `LocalService`, while the ordinary `Service.new` accepts only a `Handler` ([Service:215-234](../../LeanIn/Async/Service.lean#L215-L234), [199-213](../../LeanIn/Async/Service.lean#L199-L213), [47-52](../../LeanIn/Async/Service.lean#L47-L52)).

## Cancellation

`Entry.cancel` is the shell's own stop-handle and accounting operation, not `Task` handle preemption. While the handler is running it marks the entry cancelled, resolves the stop handle with `()`, settles the unit immediately — so `drain` no longer waits for that entry — and returns `true`. Once the answer is being published or the entry has finished it returns `false`, and an answer already going out stands. A cancelled handler's later completion is dropped and publishes nothing. `Handler.io` is not interrupted, so `drain` may return while the synchronous action still runs ([Service:276-288](../../LeanIn/Async/Service.lean#L276-L288), [229-234](../../LeanIn/Async/Service.lean#L229-L234), [453-458](../../LeanIn/Async/Service.lean#L453-L458), [80-92](../../LeanIn/Async/Service.lean#L80-L92)). The running-to-publishing transition is claimed by the same kind of atomic state check that `cancel` uses to claim success — a single `modifyGet` match on the entry's phase — so a concurrent cancel and start-of-publication cannot both succeed ([Service:280-283](../../LeanIn/Async/Service.lean#L280-L283), [305-308](../../LeanIn/Async/Service.lean#L305-L308)).

## Drain

`drain` closes the accepted channel and waits on the outstanding units, so a request queued before the close is still handled. Each entry is waited for until it settles, and a successful cancellation has already settled its own. The unit is done only after the publication computation completes, so drain covers the answer going out as well as the handler ([Service:453-458](../../LeanIn/Async/Service.lean#L453-L458), [301-314](../../LeanIn/Async/Service.lean#L301-L314), [267-274](../../LeanIn/Async/Service.lean#L267-L274)).

## The TCP serving entry point

`Runtime.serveShared` is the connection serving entry point, running on a caller-owned loop with its own drain accounting: admitted bodies are added to a `Task.Registry` and `joinAllFirstError` waits for them ([Net:1716-1719](../../LeanIn/Runtime/Net.lean#L1716-L1719), [1732-1735](../../LeanIn/Runtime/Net.lean#L1732-L1735)). It gives its body a `Conn`, not a `Req` ([Net:1760-1763](../../LeanIn/Runtime/Net.lean#L1760-L1763), [1796-1799](../../LeanIn/Runtime/Net.lean#L1796-L1799)), and there is no adapter between that entry point and a Service. Nested client `IO` on `serveShared` gets no caller-thread affinity promise ([Net:1774-1779](../../LeanIn/Runtime/Net.lean#L1774-L1779)).

### From the systems side

A `Service` is a request/response boundary: `Req` in, `Res` published. A `serveShared` serving path is a connection boundary: `Conn` bodies in, drained by it.

### From the Lean side

`Handler` and `publish` are the Service's request-to-response interface; `serveShared` instead supplies a `Conn` body and has its own `Task.Registry` drain, with no adapter.

## References

The interface is in [`docs/interface.md`](../interface.md), the full Service contract — admission, placement, the handler constructors, cancellation and drain — is in [`docs/async-guide.md:193-236`](../async-guide.md#L193-L236), and the channel contract is in [`docs/channels.md`](../channels.md).
