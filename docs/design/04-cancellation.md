# 04 — Cancellation

Cancellation crosses several boundaries: the token a step checks at fire, the first-wins settlement of a task's
cell, the counted cleanup that precedes it, the owner route for pinned requests, and the Service's own stop-handle
accounting. Keeping those boundaries apart is what keeps the claims true.

## The token at step fire

An `Item` carries an optional cancellation token and an action
([Task/Basic:681–686](../../LeanIn/Task/Basic.lean#L681-L686)).
`Item.fireWith` reads the token before it calls the action: a cancelled step is skipped whether it was enqueued
before or after the cancellation, and nothing of the step executes
([Task/Basic:714–726](../../LeanIn/Task/Basic.lean#L714-L726)).
The check is at firing. It does not preempt a step already running, and this chapter makes no claim about
interrupting an in-flight native read.

## First-wins settlement

`Task.cancelCore` sets the token and claims settlement first-wins; the cell settles only when counted cleanup
reaches terminal, so a parked finalizer delays it. The cancellation laws — including finalizer timing and the
child boundary — are in [`docs/interface.md:240-261`](../interface.md#L240-L261); the token's claim/settle path is
[`Task/Basic:531–568`](../../LeanIn/Task/Basic.lean#L531-L568) and the task path is
[`Task/Basic:1037–1084`](../../LeanIn/Task/Basic.lean#L1037-L1084).

Completion is the other writer: `settleCompleted` cannot overtake a reservation or pending cleanup
([Task/Basic:1072–1084](../../LeanIn/Task/Basic.lean#L1072-L1084)).
`Async.spawn` gives each child its own fresh token, so cancelling the parent does not stop it; that is abort rather
than structured cancellation, and a computation that wants its children stopped has to cancel them
([Task/Basic:1092–1105](../../LeanIn/Task/Basic.lean#L1092-L1105)).
The proof ladder's P7 — including “a cancelled child cannot outlive its context” — is about a task's own
cancellation and context, not parent-to-child propagation
([proof-strategy:201](../proof-strategy.md#L201-L201)).

## Counted cleanup and `Async.finally`

Finalizers are counted: `Cancel.registerCleanup` registers on the token, and the cancellation batch snapshots,
counts and closes the gate before terminal publication
([Task/Basic:608–666](../../LeanIn/Task/Basic.lean#L608-L666)).

`Async.finally` registers in the wrapper's first step, on the wrapper's own token, before the body's first step; a
cancellation before that step runs no finalizer, and from that step on the counted-cleanup protocol owns it
exactly once. Cancellation settles the task cell only after the finalizer's slot is accounted; ordinary completion
waits for it before continuing ([Task/Basic:1213–1229](../../LeanIn/Task/Basic.lean#L1213-L1229)).

## Pinned cancellation requests

`Pinned.cancel` is owner-only: the step must be on the child's executor and owner worker, and it enqueues on that
owner route; enqueuing is not settlement ([Net:581–586](../../LeanIn/Runtime/Net.lean#L581-L586)).
`Pinned.cancelShared` is the non-owner route. With a live owner route, a pending target's request is enqueued on
the captured target-owner lane, including from another executor, and the caller writes no owner-local state; the
`.ok ()` there is the enqueue acknowledgment, not settlement. Also with a live route, an already-cancelled or
settled target returns `.ok ()` without another enqueue. An unavailable route returns `.error` even when the
target is terminal ([Net:608–609](../../LeanIn/Runtime/Net.lean#L608-L609),
[617–628](../../LeanIn/Runtime/Net.lean#L617-L628)).
The full accepted-connection cancellation contract is in [`docs/pinned-conn.md:72-115`](../pinned-conn.md#L72-L115).

## Service cancellation is different

`Entry.cancel` is the Service's own stop-handle and accounting operation, not `Task` handle preemption. While the
handler is running it settles the unit, resolves the stop handle, and returns `true`; once publishing or finished
it returns `false`, and an answer already going out stands. `Handler.io` is not interrupted, so `drain` may return
while the action runs; a cancelled entry is already settled and `drain` does not wait for it
([Service:276–288](../../LeanIn/Async/Service.lean#L276-L288),
[229–235](../../LeanIn/Async/Service.lean#L229-L235),
[453–458](../../LeanIn/Async/Service.lean#L453-L458)).
The Service cancellation contract is in [`docs/async-guide.md:233-236`](../async-guide.md#L233-L236).

## One tested mailbox boundary

One tested mailbox interleaving is in [`docs/channels.md:63-69`](../channels.md#L63-L69): a parked receiver can be
woken by a `trySend` and cancelled before its retry, so the retry does not run and the value stays queued. That
page confines the claim to this point and does not generalise.

### From the systems side

Read cancellation as a token check at dispatch plus a first-wins terminal write, not as thread interruption. A
pinned cancel is a message to the owner; Service cancellation is an accounting signal.

### From the Lean side

`Task.cancel` is a token set plus the `Cancel` settlement protocol; `Async.finally` registers in the wrapper's first
step and is owned by the counted-cleanup batch.

## References

The full contracts are in [`docs/interface.md`](../interface.md), the authoring surface is in
[`docs/async-guide.md`](../async-guide.md), pinned cancellation is in
[`docs/pinned-conn.md`](../pinned-conn.md), the tested mailbox boundary is in
[`docs/channels.md`](../channels.md), and the proof ladder is in
[`docs/proof-strategy.md`](../proof-strategy.md).
