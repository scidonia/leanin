# 05 — Cancellation

Cancellation targets a computation already in flight — a spawned `Task`, mid-step or waiting on something, that somebody no longer wants carried through: a client disconnected, a deadline passed ([06 — I/O and timers](06-io-and-timers.md) covers that case in full), the caller gave up explicitly, or a sibling failed, so the caller explicitly cancelled the others. "Just stop running it" doesn't work here, for the usual reason it never does in a concurrent system: the computation might be mid-step, might already have produced an effect, might own cleanup that has to run before anyone can safely act on its result, and might have children depending on it. Cancellation has to give a precise answer at every one of those points, which is why this chapter is a sequence of boundaries rather than one rule, and keeping those boundaries apart is what keeps the claims true: the token a step checks before it runs at all, the first-wins race over whether completion or cancellation gets to settle the result, the counted cleanup that has to finish before that settlement, and the extra step a request for a pinned (owner-bound) computation takes to reach its owner.

## The token at step fire

An `Item` carries an optional cancellation token and an action ([Task/Basic:681–686](../../LeanIn/Task/Basic.lean#L681-L686)). `Item.fireWith` reads the token before it calls the action: a cancelled step is skipped whether it was enqueued before or after the cancellation, and nothing of the step executes ([Task/Basic:714–726](../../LeanIn/Task/Basic.lean#L714-L726)). The check is at firing. It does not preempt a step already running, and this chapter makes no claim about interrupting an in-flight native read.

## First-wins settlement

A task's result cell is written once ([01 — Mental model](01-mental-model.md) covers the `Join` this settles). Normal completion and cancellation are two different things that can try to write it, and they can race — a cancellation request can arrive right as the computation is about to finish on its own, or the computation can finish right as someone asks to cancel it. The cell needs one final, unambiguous answer, so something has to decide who wins that race rather than letting whichever one happens to run last silently overwrite the other. A fixed preference would be wrong either way: always preferring completion could make a cancellation request lose even when it arrived first, so a caller who explicitly asked to stop gets told it ran anyway; always preferring cancellation could erase a real result that had already won the race, discarding completed work for no reason. First-wins settles whichever of the two actually got there first, and discards the other — no fixed preference, just whatever happened first.

`Task.cancelCore` sets the token and claims settlement first-wins; the cell settles only when counted cleanup reaches terminal (after its finalizers finish), so a parked finalizer delays it. The cancellation laws — including finalizer timing and the child boundary — are in [`docs/interface.md:240-261`](../interface.md#L240-L261); the token's claim/settle path is [`Task/Basic:531–568`](../../LeanIn/Task/Basic.lean#L531-L568) and the task path is [`Task/Basic:1037–1084`](../../LeanIn/Task/Basic.lean#L1037-L1084).

Completion is the other writer: `settleCompleted` cannot overtake a first-wins settlement claim or pending cleanup ([Task/Basic:1072–1084](../../LeanIn/Task/Basic.lean#L1072-L1084)). `Async.spawn` gives each child its own fresh token, so cancelling the parent does not stop it; that is abort rather than structured cancellation, and a computation that wants its children stopped has to cancel them ([Task/Basic:1092–1105](../../LeanIn/Task/Basic.lean#L1092-L1105)). P7 on the model's property ladder is “cancellation correctness”: a cancelled task never observes a post-cancellation step, cancellation is idempotent, and a cancelled child cannot outlive its context. It is about a task's own cancellation and context, not parent-to-child propagation ([proof-strategy:201](../proof-strategy.md#L201-L201)).

## Counted cleanup and `Async.finally`

Finalizers are counted: `Cancel.registerCleanup` registers on the token, and the cancellation batch snapshots and counts open entries before closing the gate; later registrations, before settlement, are counted and dispatched immediately rather than joining that batch ([Task/Basic:608–666](../../LeanIn/Task/Basic.lean#L608-L666)).

`Async.finally` registers in the wrapper's first step, on the wrapper's own token, before the body's first step; a cancellation before that step runs no finalizer, and from that step on the counted-cleanup protocol owns it exactly once. Cancellation settles the task cell only after the finalizer's slot is accounted; ordinary completion waits for it before continuing ([Task/Basic:1213–1229](../../LeanIn/Task/Basic.lean#L1213-L1229)).

For example, a task holding a handle could use its finalizer to close it. The motivating case on record is a failing close ([decisions:502](../decisions.md#L502)), not evidence of an established resource-management abstraction in LeanIn. A cleanup failure is published on the separate `Task.awaitCleanup`/`PinnedTask.awaitCleanup` channel, not folded into the task's cancellation result ([docs/interface.md:160](../interface.md#L160)).

## Pinned cancellation requests

`Pinned.cancel` is owner-only: the step must be on the child's executor and owner worker, and it enqueues on that owner route; enqueuing is not settlement ([Net:581–586](../../LeanIn/Runtime/Net.lean#L581-L586)). `Pinned.cancelShared` is the non-owner route, and it has three outcomes:

- **A live owner route, and a pending target:** the request is enqueued on the captured target-owner lane, even from another executor, and the caller writes no owner-local state. The `.ok ()` is the enqueue acknowledgment, not settlement.
- **A live owner route, and a target already cancelled or settled:** the call returns `.ok ()` without another enqueue.
- **No owner route:** the call returns `.error`, even when the target is terminal.

Those three outcomes are the operation's own cases ([Net:606–610](../../LeanIn/Runtime/Net.lean#L606-L610), [617–628](../../LeanIn/Runtime/Net.lean#L617-L628)).

The full accepted-connection cancellation contract is in [`docs/pinned-conn.md:72-115`](../pinned-conn.md#L72-L115).

## One tested mailbox boundary

This is a worked example applying the chapter's general cancellation rule.

[03 — Synchronization](03-synchronization.md) introduces the channel — a bounded mailbox — and walks through this exact interleaving in its own worked example; this section connects it back to the general rule above.

This section tests a question specific to a value-bearing wakeup: `trySend` enqueues its value before waking the parked receiver, and the receiver's retry is what dequeues it. Since cancellation is checked when that retry fires — not during the wait — the general rule that a cancelled step is skipped does not by itself answer whether the already-enqueued value survives. In the tested interleaving, the retry body does not run and the value stays queued; a later `tryRecv` can return it ([`docs/channels.md:63-69`](../channels.md#L63-L69)). The claim is limited to this one interleaving and does not generalise to other points in a send or receive.

### From the systems side

Read cancellation as a token check at dispatch plus a first-wins terminal write, not as thread interruption. A pinned cancel is a message to the owner; the Service's own stop-handle accounting is [07 — Service](07-service.md).

### From the Lean side

`Task.cancel` is a token set plus the `Cancel` settlement protocol; `Async.finally` registers in the wrapper's first step and is owned by the counted-cleanup batch.

## References

The full contracts are in [`docs/interface.md`](../interface.md), the authoring surface is in [`docs/async-guide.md`](../async-guide.md), pinned cancellation is in [`docs/pinned-conn.md`](../pinned-conn.md), the tested mailbox boundary is in [`docs/channels.md`](../channels.md) (worked through again in [03 — Synchronization](03-synchronization.md)), and the proof ladder is in [`docs/proof-strategy.md`](../proof-strategy.md).
