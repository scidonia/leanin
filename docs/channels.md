# Channels and the mailbox pattern

A bounded `Task.Sync.Channel α` is LeanIn's mailbox: it holds values, parks a sender while it is full, and parks a receiver while it is empty and open. The pattern this page describes uses one channel for fan-in: **one receiving computation on one runtime carrier, and many sending computations on other carriers**. The bounded buffer, rather than an unbounded one, is what applies back-pressure to the senders. The examples on this page use capacities 1 and 2.

A `Channel` is opaque: its representation is private. The operations below are the public operations used on this page, not the whole public surface.

**No ordering promise.** The public Channel surface promises no FIFO, arrival-order or waiter order. Which of several parked senders a receive admits, the order in which concurrently offered messages are delivered, and which parked waiter a wake serves are all unspecified; the implementation's current queue order is not an API promise. A downstream protocol that needs order — one request outstanding at a time, a per-connection sequence number, a single writer — must establish that order itself. The examples below state order only where their gates bind it, and each such statement is scoped to the test that observed it ([`tests/channel-mailbox-contract.md`](../tests/channel-mailbox-contract.md); [#116](https://github.com/scidonia/leanin/issues/116)).

## Public operations used here

| operation                  | shape                       | behaviour                                                                                                                                                                                    |
| -------------------------- | --------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Channel.new α cap`        | `IO (Channel α)`            | The examples on this page create channels with capacities 1 and 2.                                                                                                                           |
| `Channel.send c v`         | `Task.Async SendResult`     | Parks while the queue is full. Reports `.sent` or, once the channel is closed, `.closed`; a blocking send never reports `.full`.                                                             |
| `Channel.trySend c v push` | `IO SendResult`             | Never parks. Reports `.sent` when the value enters the queue, `.full` when it does not fit, and `.closed` when the channel is closed.                                                        |
| `Channel.recv c`           | `Task.Async (RecvResult α)` | Parks while the queue is empty and open. Reports `.value v` for a dequeued value, and `.closed` once the queue is drained and the channel closed; a blocking receive never reports `.empty`. |
| `Channel.tryRecv c push`   | `IO (RecvResult α)`         | Never parks. Reports `.value v`, `.empty` for an open empty channel, or `.closed` for a closed drained one. A closed channel with buffered values still reports them first.                  |
| `Channel.close c`          | `IO Unit`                   | Later `send`/`trySend` return `.closed`; `tryRecv` reads a buffered value after close, then `.closed`; a second call returns normally.                                                       |

`SendResult` is `.sent`, `.full` or `.closed`; `RecvResult α` is `.value v`, `.empty` or `.closed`. A refused offer is always visible to the sender — it is never a silent drop.

## One owner receiver, many senders

The mailbox pattern registers one receiving computation on one carrier and lets multiple computations on other carriers send. A receive parks the *computation*, not the carrier, so an owner carrier can keep serving other work while its receiver waits. When a send finds room, it enqueues the value and wakes the parked receiver; the receive itself — the dequeue — then runs on the carrier that owns the receiver.

With a capacity-one mailbox and three offers from two sender carriers, the MB2 scenario observes the first offer queued, the second and third senders parked on the full queue, and all three sends completing with `.sent` once the receiver takes the queued values. It also observes that each send is matched by exactly one receive carrying the same request identifier and payload (`tests/channel-mailbox-contract.md:86-95,105-116`), so every message in that run was consumed once and carried its own payload. That is an observation of one gated scenario, not a delivery-order promise: MB2 states explicitly that the order in which concurrently offered messages are consumed is not asserted (`tests/channel-mailbox-contract.md:188-191`).

## Offers and pressure

`send` is the back-pressured offer: while the queue is full, the sending computation parks and is woken when a receive frees a slot. The examples here use capacities 1 and 2. `trySend` is the refuse-now offer: it never parks, and a sender that cannot afford to wait sees `.full` and can choose another action. Neither form drops a value silently.

## Close and buffered values

`close` closes the channel, and later `send` and `trySend` calls return `.closed`. A `tryRecv` reads a buffered value after the close, then reports `.closed`. In the observed cases, a parked sender on a full channel returns `.closed` after a close, and a parked receiver on an empty channel returns `.closed`. A second `close` call returns normally.

## Cross-carrier wake

A blocking operation that parks records the carrier of the computation that registered it. A later operation that can serve it — a send with room, a receive with a queued value, a `trySend`, a `tryRecv`, or a `close` — wakes that computation on its recorded owner. The retry of the parked receive or send then runs on the owner carrier, not on the carrier that produced the wake. This is what keeps a receiver with its owner: a sender on another carrier hands over the offer, and the owner performs the receive.

A computation registered outside the runtime records no owner, and `close` wakes such a waiter on the shared route rather than on an owner.

## Cancellation at the tested boundary

One cancellation point is pinned for the mailbox. A receiver parked under a cancellation token can be woken by a `trySend` that enqueues a value, and then be cancelled before its retry runs. In that case the retry body does not run and the value is not consumed: it stays in the queue and a later `tryRecv` returns it. That is the only cancellation interleaving this page states; it does not generalise to other points in a send or receive.

## One-shot request and reply

A request/reply mailbox carries a `Task.Join α` value inside each message. The sender creates its own cell with `Task.Join.new`, sends the message containing the cell, and registers on the cell with `Task.Join.onReady`. The receiving computation handles the request and resolves the cell with `Task.Join.resolve`; the value is then delivered to the sender's registered continuation.

`Join.onReady` runs its continuation immediately when the cell is already resolved, so an answer that arrives before the sender awaits is not lost. The cell's one-shot behaviour is **structural**, not a proved theorem: `Join.resolve` publishes its value through the release compare-exchange before taking the waiter mutex only to drain registered waiters, throws when another writer has already published, and delivers drained waiters after releasing that mutex; `Join.value?` is an acquire-only read of the published value, while the waiter mutex coordinates registration against draining (`LeanIn/Task/Basic.lean:1492-1500,1592-1600,1856-1858). The separate `Join.resolveFirst?` is the first-wins operation: it reports whether this call won, and a later writer is ignored rather than refused (`LeanIn/Task/Basic.lean:1613-1624`). A task completion uses it only after winning its token's settlement (`LeanIn/Task/Basic.lean:1789-1803`). No theorem proves `Task.Join`, either resolution operation, or delivery of its waiters; the published value is one-shot because both resolution operations use the release compare-exchange, the waiter mutex coordinates registration against draining, and `Join.value?` is an acquire-only read; in this pattern, each request has its own cell and only its receiving computation resolves it (`LeanIn/Task/Basic.lean:1492-1500,1592-1624,1856-1858; c/netuv.c:423-465).

The model carries two separate one-shot and accounting results, and neither is a model of `Task.Join`. The P4 delivery-cell model proves that a published descriptor slot is never replaced — one-shot publication (`LeanIn/Model/Cell.lean:8-14,309-311,330-334`) — over an abstract slot with borrows, readers and a finalizer credit. The cancellation model proves that an accepted slot starts at most once and is terminally accounted at most once (`LeanIn/Model/Cancel.lean:1679-1684`), which is settlement accounting rather than message delivery. They are evidence about those protocols; reading either as a model of `Task.Join`'s resolve/onReady path would be a scope error.

Operational evidence for the request/reply pattern is MB3, and it is operational evidence only, not proof. Its duplicate-resolution control records `attempt=refused` and `observed=first-reply`, so a second resolution is refused and the first value stands; each dispatcher record's `replyTo` and `reply` match the sender that recorded them (`tests/channel-mailbox-contract.md:135-142,158-163`). The control deliberately runs on a **separate** `Task.Join` cell, not on either request's cell (`tests/channel-mailbox-contract.md:202-204`): it pins what a second resolution does, while the two request cells are each resolved once. MB3 asserts nothing about concurrent message order (`tests/channel-mailbox-contract.md:188-191`).

Each request gets its own cell. A reply is bound to the request that carried that cell, so a sender reads its own answer rather than another request's — MB3's matching records are the observation of that binding in its run.

## Selecting among Task handles

The observed use is `Task.select h1 [h2]` on two gated handles: the first handle made ready was the one selected, together with its value. The other handle was not cancelled and remained awaitable, returning its own value once its gate was released. This page states only that two-handle, gated case; it makes no claim about select over other handle counts, about already-resolved handles, or about simultaneous readiness.

## Limits

- No fairness, priority, arrival-order or timing claim. Every order in this page is an order of operations, not a duration.
- This fan-in pattern uses one receiving computation; it is not a broadcast and not a multi-consumer work queue.
- The cancellation statement above is limited to the one tested interleaving.
- The examples on this page use capacities 1 and 2.

## Native core and sibling handoffs

`Task.Sync.Channel` is backed by the native core `leanin-core/c/sync_core.c` behind the generic bindings in `LeanInCore.Native.SyncCore` (`leanin-core/LeanInCore/Native/SyncCore.lean`) and the `CancelPort`/`ParkOutcome` callback contract in `LeanInCore.Sync.Ops` (`leanin-core/LeanInCore/Sync/Ops.lean`) ([D36](decisions.md#L663-L684), [primitive-theory — Native sync core](primitive-theory.md#native-sync-core), [`tests/native-sync-contract.md`](../tests/native-sync-contract.md)). The native core source, abstract model (`LeanInCore.Model.RuntimeContract`) and generic bindings live in `leanin-core/`; the concrete channel state machine (`LeanInCoreProofs.Model.SyncCoreConcrete`) and its test-only C trace drivers (`leanin-core-proofs/C/`) live in `leanin-core-proofs/`, which an ordinary LeanIn build does not resolve or build. `LeanIn.Task.Sync` keeps the public API and route/cancellation/owner-stop/close/drain policy. The package boundary does not isolate Lean ABI/GC/refcount/mark-MT; no C-source, weak-memory, linearizability, progress/fairness or refinement proof is claimed. The public API, typed outcomes and opacity are unchanged; the core holds the ring, closed bit and parked-waiter lists under one `pthread_mutex_t` with C11 `_Atomic` waiter-node phase and closed/destroyed flags, and there is no lock-free fast path. Lean keeps the wake routes, owner-keyed close settlement and cancellation steps. `WaitGroup` remains Lean under `Std.Mutex`.

Limits: no fairness, waiter-order or delivery-order claim beyond the existing no-ordering promise; a carrier can block while a native pthread-mutex transaction runs (the slow park path reads `Cancel.isSet` with an acquire load of the atomic flag under the core lock, not a second lock); a plain `Cancel.set` without drain invokes no watcher, so a set-token native node is skipped by `Item.fire` and swept at the next detach, close, cancel or destroy (while `Cancel.cancel` and scope drain unlink immediately); there is no public destroy; finalizer quiescence is GC-driven and not prompt; and the bounded ring grows on demand (logical `Nat` capacity, no eager allocation; capacity zero is refused).

A waiter registered on an owner executor that stops is settled `.closed` through the pre-registered owner-keyed close item on its owner lane, not by a retry; the owner-route and cancellation boundary is pinned by [`tests/channel-owner-route-contract.md`](../tests/channel-owner-route-contract.md). See [03 — Synchronization](design/03-synchronization.md#lane-handoff-primitives) for the separate lane-handoff families: `LeanIn.Runtime.LaneHandoff.Spsc`, `Mpsc` and `MpscControl` are distinct specialized dispatch shapes, not `Channel` replacements; `ParkedLane.Home` and `Task.Sync.Channel` are unchanged.
