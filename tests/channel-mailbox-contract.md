# The mailbox fan-out pattern on the public Channel boundary

A bounded `Task.Sync.Channel` is the whole mailbox: one owner receiver on one runtime carrier drains it, many worker senders on other carriers offer it work, and the capacity is what refuses or parks an offer rather than letting an unbounded queue absorb pressure. This contract pins that pattern at the public operations a downstream caller sees: `Channel.new`, `trySend`, `tryRecv`, `send`, `recv` and `close`, `Task.Join`'s `new`/`resolve`/`onReady`, and `Task.select` composed with `Task.Async.await`.

Every Channel, reply-cell, and select operation under test is a public operation. No scenario reads a channel's representation, a waiter record, a context's route field, or a task's cell state. Local synchronization uses one-shot `IO.Promise`s and mutex/condition-variable events; neither is the request/reply mechanism under test: MB3's request/reply cells are `Task.Join` values carried inside the messages. No scenario reaches a network service, a model, or a live clock.

Command: `nix develop -c bash tests/channel-mailbox-contract.sh MB1` (likewise `MB2`, `MB3`), from the repository root.

## The fixture

The script compiles one temporary Lean caller against the tree under test. It builds the `tcpClient` executable, compiles the caller with `lake env lean --stdin -c`, and links it with that build's response file after removing the executable's own root object and the `-lnetuv` flag already covered by the response file's explicit `libnetuv.a` archive, so the caller runs against the library built from this tree's source. A path-only or no-package manifest needs only a built `.lake`; `.lake/packages` is required only when the manifest declares non-path packages. The caller creates an executor of three workers, starts three carriers, waits for the carriers to record themselves, and prints one `actors|worker0Tid=...|worker1Tid=...|worker2Tid=...|callerTid=...` record naming the three carrier threads in worker order and the calling thread.

Work is placed on a named carrier with `Sched.Executor.pushPinnedRaw`, and each computation is a `Task.Item.ofIndexed` root whose action calls `Runtime.fired`, or a `Task.Item.ofAction` gate, which builds the contexts the runtime builds at fire time. Ordering is carried by one-shot gates the caller opens at prescribed points and by sequence numbers the caller's gates bound, never by an elapsed time. Every observation is an operation result, a thread id, or a sequence number.

Records are `|`-separated `key=value` members with a tag first. The script reads a member by field name — never by position — so a reordered record parses identically, and it derives each expected value from the record that owns the input rather than retyping it. Each scenario also runs a same-run checker control: the record set is permuted in field order and must still be accepted, and one compared field is then changed while every token of the set is preserved and the scenario must reject the result. Those controls validate the checker, not the library.

## MB1 — a bounded channel reports empty, sent, full and closed, and close drains what it held

**Actor.** A downstream Lean consumer of `LeanIn.Task.Sync.Channel`.

**Boundary.** Public `Channel.new`, `trySend`, `tryRecv` and `close`, with the send and receive operations carried by the step's own route from the public `Task.Async.push`.

**Given.** One capacity-one open channel; an empty read; the uniquely labeled values `message-1` and `message-2`; and after the close, the value `message-3` for the late attempt.

**When.** The consumer reads the empty channel, sends `message-1`, attempts `message-2` while the buffer is full, closes while `message-1` is still queued, reads once, reads again after the buffer is drained, attempts a send after close, and closes a second time.

**Then.** Exactly eight `mb1|step=...|result=...` records exist, one per step, and the three send steps also carry `payload`:

| step           | requirement                                                                    |
| -------------- | ------------------------------------------------------------------------------ |
| `empty`        | `result` is `empty`                                                            |
| `send-first`   | `result` is `sent`, and its `payload` is `message-1`                           |
| `send-full`    | `result` is `full`                                                             |
| `close`        | `result` is `ok`, the record the caller writes once the close call returned    |
| `read-queued`  | `result` is `value:` followed by the `send-first` record's own `payload` field |
| `read-drained` | `result` is `closed`                                                           |
| `send-late`    | `result` is `closed`                                                           |
| `close-again`  | `result` is `ok`                                                               |

The `sent` and `value:` outcomes are affirmative controls for the result detector: the same run reports the two outcomes the assertions below must distinguish from refusal and from a drained channel, and the queued read is bound to the first send's payload field rather than to a token in joined output. A mutation that keeps every payload token present but changes the queued read's recorded result to the other offered value must be rejected.

**Why.** A capacity-one buffer must be able to refuse an offer and say so, and a close must not discard the work it accepted: a consumer that loses the queued value on close silently drops a message.

## MB2 — one owner receiver serves many senders, and capacity-one pressure parks the senders

**Actor.** One consumer computation pinned on worker 0; a sender computation pinned on worker 1 that offers two messages; a sender computation pinned on worker 2 that offers one; and an off-carrier caller acting as gate controller.

**Boundary.** Public `Channel.new`, `Channel.send` and `Channel.recv`, with everything placed through the runtime's public carrier and item entry points. No waiter, channel representation, or route field is read.

**Given.** One capacity-one channel of `(requestId, payload)` pairs, with the three offers `req-a1`/`payload-a1`, `req-a2`/`payload-a2` and `req-b1`/`payload-b1`. The receiver registers on worker 0 first, and a gate queued behind it holds that carrier. Sender A's first send fits; its second parks on the full buffer, and a gate queued behind sender A holds worker 1. Sender B's send starts only after the buffer is already full, so it parks too, and a gate queued behind it holds worker 2. The caller waits until both senders are registered before it releases the receiver.

**When.** The caller releases the receiver only after one value is queued and two sends are parked, and releases the senders' carriers only after the receiver's first receive is recorded. The receiver then drains three values with blocking `recv`, and the caller waits for all three sends and all three receives to record.

**Then.** Exactly one `actors` record and exactly three records of each shape exist:

```
mb2|kind=send|requestId=...|payload=...|result=...|seq=...
mb2|kind=recv|requestId=...|payload=...|ownerTid=...|seq=...
```

- The three carrier thread ids in the `actors` record are pairwise distinct.
- Every send records `result` `sent`: all three offers eventually complete, which is the affirmative post-dequeue completion control for the parked sends.
- Every receive record's `ownerTid` is the `actors` record's `worker0Tid`: the single receiver runs on the one named owner carrier, and no receive ran on a sender's carrier.
- The three sends carry distinct `requestId`s and distinct `payload`s, so a pairing cannot be satisfied by a repeated label.
- Exactly one send's `seq` precedes the first receive's `seq`, and that send's `requestId` and `payload` are the ones the first receive recorded: the buffer held exactly the one offer its capacity allowed, and the receive that followed took that same offer.
- Each send is matched by exactly one receive record with the same `requestId` and the same `payload`, and each receive by exactly one such send: every message is consumed once and arrives with its own payload, not with another message's.

A permutation of the field order must be accepted, and a mutation that rotates `requestId` between receive records while preserving every payload and token must be rejected.

**Why.** Capacity one only means something if the second and third offers really wait for a receive to free room; and a fan-in mailbox is only usable if the single reader never mixes one sender's identifier with another sender's payload, or consumes a message twice.

## MB3 — each request carries its own one-shot reply cell, and select leaves the loser usable

**Actor.** A dispatcher computation pinned on worker 0 that receives requests; two sender computations pinned on workers 1 and 2 that await their own reply cells; and the off-carrier caller as gate controller.

**Boundary.** Public `Channel.new`, `Channel.send` and `Channel.recv` for the messages; `Task.Join.new`, `Task.Join.resolve` and `Task.Join.onReady` for the reply cells; and `Task.select` composed with `Task.Async.await` for the selection.

**Given.** One channel of capacity two carrying `(requestId, replyTo, Task.Join String)` messages, so both requests can be received before the dispatcher is allowed to answer. Request `req-a` carries the reply-to label `reply-a` and request `req-b` carries `reply-b`, each with a cell its own sender created and awaits. A separate `Task.Join` cell is reserved for the duplicate-resolution control.

**When.** The dispatcher receives both requests, then resolves each request's cell with `reply:<requestId>` under gates the caller opens one request at a time; each sender awaits the cell it created and records the value it observed. The caller then resolves the control cell with `first-reply`, attempts a second resolution with `second-reply` and catches the refusal, and reads the control cell at `Task.Join.onReady`. Finally the caller starts `Task.select` over two gated computations pinned on workers 1 and 2, releases the first one's gate, records the selection, releases the loser's gate only after the selection returned, and awaits the loser.

**Then.** The following records exist exactly once per named actor or kind:

```
mb3|kind=sender|requestId=...|replyTo=...|sendResult=...|reply=...
mb3|kind=dispatch|requestId=...|replyTo=...|reply=...
mb3|kind=duplicate|attempt=...|observed=...
mb3|kind=select|winnerIndex=...|winnerValue=...|loserValue=...|selectSeq=...|gate2Seq=...|loserSeq=...
```

- Each sender records `sendResult` `sent`, and its `reply` is `reply:` followed by its own `requestId`.
- Exactly one dispatcher record names each request's `requestId`, and the two dispatcher records name different requests.
- Each dispatcher record's `replyTo` equals the `replyTo` its own sender recorded, and its `reply` equals the value that sender observed: the answer is bound to the request that carried that reply-to label, not merely to a request in the same run.
- The duplicate-resolution control records `attempt` `refused` and `observed` `first-reply`: a second resolution is refused rather than replacing the first value, and the successful first resolution is the affirmative control for the refusal.
- The select record has decimal `winnerIndex` `0` and `winnerValue` `value-h1` — the handle whose gate the caller released first — while `loserValue` is `value-h2`, the loser's own value, distinct from the winner's.
- `selectSeq`, `gate2Seq` and `loserSeq` are decimal and satisfy `selectSeq < gate2Seq < loserSeq`: the loser's gate was released only after select returned, and the loser's value was observed only after that release, so awaiting the loser returned its own result rather than a cancelled handle.

A permutation of the field order must be accepted, and a mutation that exchanges the two dispatcher records' `replyTo` values while preserving every request id, reply and token must be rejected.

**Why.** A one-shot response cell is what makes a request/reply mailbox one-to-one: if a second resolution can overwrite the first, or if a reply reaches a different request's cell, a sender can read another sender's answer. Select must report the ready handle without cancelling the other, because the loser is still work the caller owns.

## Exit codes

| status | meaning                                                                                                                                                                                                                                                                                                                                                                                                            |
| ------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 0      | every assertion of the selected scenario holds                                                                                                                                                                                                                                                                                                                                                                     |
| 1      | the selected scenario's own Then failed: a recorded result names a different outcome than the one pinned, a queued value is not the payload the same run sent, a send did not complete after room freed, a receive ran outside the owner carrier or paired with another message's payload, a reply is not bound to its own request, a second resolution was accepted, or the selection and loser order do not hold |
| 2      | setup failure: the target did not build, the caller did not compile or link, the caller exited nonzero, a record is missing, repeated or malformed, a field is not the decimal or field shape the scenario needs, a gate did not arrive, a checker control was insensitive, or the watchdog expired                                                                                                                |

## Limits

- No fairness or arrival-order claim. Which of two parked senders a receive admits, and the order in which concurrently offered messages are consumed, are not asserted; MB2 only requires that each message keeps its own identifier and payload and is consumed once, and that exactly one offer completed before the first receive. A change that reorders the parked senders' completion is therefore not a failure of this contract.
- No timing claim. Every order is a sequence number the caller's own gates bound, and no assertion compares elapsed time or reads a clock. The build and invocation watchdogs bound setup and waits the fixture cannot force; their expiry is exit 2.
- MB1 exercises only the non-blocking `trySend`/`tryRecv` pair for its result vocabulary; blocking behaviour and backpressure are MB2's subject, and MB1 does not speak to parked operations.
- MB3's selection is gated in the caller's order: the winner is the handle whose gate was released first. The scenario says nothing about a tie between handles that are already resolved, about which of two handles that become ready together is chosen, or about select over more than two handles. `tests/executor-contract.md` SC16 is the existing select coverage: neither of its handles is resolved when select is called, and it asserts first-ready and loser await, not tie-breaking among already-resolved handles.
- The duplicate-resolution control runs on its own `Task.Join` cell, not on a request's cell; it pins the refuse-a-second-resolution behaviour and what the first resolution is observed as. The two request cells are resolved once each.
- Cancellation and the owner route a wake is delivered to are not exercised here. `tests/channel-owner-route-contract.md` CO1–CO3 carry that evidence at the same public Channel boundary, and this contract composes with it rather than replacing it.
- The scenario records are the actors' own annotations. They can state results, thread ownership and the ordering the gates establish; they cannot observe anything an actor does not name, so a trace of this kind can falsify the behaviour it pins and cannot establish that the behaviour is adequate.
