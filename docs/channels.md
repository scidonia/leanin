# Channels and the mailbox pattern

A bounded `Task.Sync.Channel α` is LeanIn's mailbox: it holds values, parks a sender while it
is full, and parks a receiver while it is empty and open. The pattern this page describes uses one channel for
fan-in: **one receiving computation on one runtime carrier, and many sending computations on other carriers**.
The bounded buffer, rather than an unbounded one, is what applies back-pressure to the senders. The examples
on this page use capacities 1 and 2.

A `Channel` is opaque: its representation is private. The operations below are the public operations used on
this page, not the whole public surface.

## Public operations used here

| operation | shape | behaviour |
|---|---|---|
| `Channel.new α cap` | `IO (Channel α)` | The examples on this page create channels with capacities 1 and 2. |
| `Channel.send c v` | `Task.Async SendResult` | Parks while the queue is full. Reports `.sent` or, once the channel is closed, `.closed`; a blocking send never reports `.full`. |
| `Channel.trySend c v push` | `IO SendResult` | Never parks. Reports `.sent` when the value enters the queue, `.full` when it does not fit, and `.closed` when the channel is closed. |
| `Channel.recv c` | `Task.Async (RecvResult α)` | Parks while the queue is empty and open. Reports `.value v` for a dequeued value, and `.closed` once the queue is drained and the channel closed; a blocking receive never reports `.empty`. |
| `Channel.tryRecv c push` | `IO (RecvResult α)` | Never parks. Reports `.value v`, `.empty` for an open empty channel, or `.closed` for a closed drained one. A closed channel with buffered values still reports them first. |
| `Channel.close c` | `IO Unit` | Later `send`/`trySend` return `.closed`; `tryRecv` reads a buffered value after close, then `.closed`; a second call returns normally. |

`SendResult` is `.sent`, `.full` or `.closed`; `RecvResult α` is `.value v`, `.empty` or `.closed`. A refused
offer is always visible to the sender — it is never a silent drop.

## One owner receiver, many senders

The mailbox pattern registers one receiving computation on one carrier and lets multiple computations on
other carriers send. A receive parks the *computation*, not the carrier, so an owner carrier can keep serving
other work while its receiver waits. When a send finds room, it enqueues the value and wakes the parked
receiver; the receive itself — the dequeue — then runs on the carrier that owns the receiver.

With a capacity-one mailbox and three offers from two sender carriers, the first offer is queued, the second
and third senders park on the full queue, and all three sends complete with `.sent` once the receiver takes the
queued values. Every message is consumed exactly once, and each receive carries the request identifier and
payload of the offer it took rather than another message's.

## Offers and pressure

`send` is the back-pressured offer: while the queue is full, the sending computation parks and is woken when
a receive frees a slot. The examples here use capacities 1 and 2. `trySend` is the refuse-now offer: it never
parks, and a sender that cannot afford to wait sees `.full` and can choose another action. Neither form drops
a value silently.

## Close and buffered values

`close` closes the channel, and later `send` and `trySend` calls return `.closed`. A `tryRecv` reads a buffered
value after the close, then reports `.closed`. In the observed cases, a parked sender on a full channel
returns `.closed` after a close, and a parked receiver on an empty channel returns `.closed`. A second `close`
call returns normally.

## Cross-carrier wake

A blocking operation that parks records the carrier of the computation that registered it. A later operation
that can serve it — a send with room, a receive with a queued value, a `trySend`, a `tryRecv`, or a `close` —
wakes that computation on its recorded owner. The retry of the parked receive or send then runs on the owner
carrier, not on the carrier that produced the wake. This is what keeps a receiver with its owner: a sender on
another carrier hands over the offer, and the owner performs the receive.

A computation registered outside the runtime records no owner, and `close` wakes such a waiter on the shared
route rather than on an owner.

## Cancellation at the tested boundary

One cancellation point is pinned for the mailbox. A receiver parked under a cancellation token can be woken by
a `trySend` that enqueues a value, and then be cancelled before its retry runs. In that case the retry body
does not run and the value is not consumed: it stays in the queue and a later `tryRecv` returns it. That is the
only cancellation interleaving this page states; it does not generalise to other points in a send or receive.

## One-shot request and reply

A request/reply mailbox carries a `Task.Join α` value inside each message. The sender creates its own cell with
`Task.Join.new`, sends the message containing the cell, and registers on the cell with `Task.Join.onReady`. The
receiving computation handles the request and resolves the cell with `Task.Join.resolve`; the value is then
delivered to the sender's registered continuation.

`Join.onReady` runs its continuation immediately when the cell is already resolved, so an answer that arrives
before the sender awaits is not lost. `Join.resolve` is deliberately strict: a second resolution throws rather
than replacing the first value, which makes a request cell one-shot.

Each request gets its own cell. A reply is bound to the request that carried that cell, so a sender reads its
own answer rather than another request's.

## Selecting among Task handles

The observed use is `Task.select h1 [h2]` on two gated handles: the first handle made ready was the one
selected, together with its value. The other handle was not cancelled and remained awaitable, returning its
own value once its gate was released. This page states only that two-handle, gated case; it makes no claim
about select over other handle counts, about already-resolved handles, or about simultaneous readiness.

## Limits

- No fairness, priority, arrival-order or timing claim. Every order in this page is an order of operations, not
  a duration.
- This fan-in pattern uses one receiving computation; it is not a broadcast and not a multi-consumer work queue.
- The cancellation statement above is limited to the one tested interleaving.
- The examples on this page use capacities 1 and 2.
