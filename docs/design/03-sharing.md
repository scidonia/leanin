# 03 — Sharing

The executor schedules at two scales: a pool for each worker, and one shared inject
([Executor:379–395](../../LeanIn/Sched/Executor.lean#L379-L395)).
This chapter follows the ordinary path between a worker's pool and the shared list, then the `Shared` computation
type, which is a different use of the word “shared.” The owner-only pinned lane from the previous chapter is a
third route; `takeFor` may alternate it with the ordinary path, but its mechanics are not repeated here
([Executor:745–750](../../LeanIn/Sched/Executor.lean#L745-L750)).

## The worker's pool

A pool is a worker's own bounded FIFO ring plus a one-slot LIFO buffer. Submission appends to the ring, and
overflow returns the newer half for the shared inject; spawn puts the new task in the slot
([Pool:41–57](../../LeanIn/Sched/Pool.lean#L41-L57),
[Pool:181–228](../../LeanIn/Sched/Pool.lean#L181-L228)).
Both act on that worker's own pool, not the shared list.

The LIFO slot is served while its allowance lasts. When the allowance is spent with the slot occupied, the slot is
cleared for the shared inject before the ring is consulted
([Pool:136–171](../../LeanIn/Sched/Pool.lean#L136-L171)).

The ordinary take runs that pool decision. If it finds no item, it tries one steal from the next worker's ring only
when another worker exists, then pops the shared inject
([Executor:711–743](../../LeanIn/Sched/Executor.lean#L711-L743)).
The steal takes one item from the victim's ring and never the LIFO slot
([Executor:695–709](../../LeanIn/Sched/Executor.lean#L695-L709),
[Pool:90–93](../../LeanIn/Sched/Pool.lean#L90-L93)).

When nothing is found, the worker parks only after re-checking its own queue, pinned lane, shared list and stopping
flag ([Executor:771–811](../../LeanIn/Sched/Executor.lean#L771-L811)).
The operational contracts for queue order, the allowance and the scheduling obligations are in
[`docs/interface.md:25–69`](../interface.md#L25-L69),
[`docs/interface.md:111–126`](../interface.md#L111-L126), and
[`docs/interface.md:160–168`](../interface.md#L160-L168).

## The shared inject

The inject is one cell holding the shared items and the idle bookkeeping, under one lock; the lock order is pool
before inject ([Executor:19–36](../../LeanIn/Sched/Executor.lean#L19-L36)).

`Executor.pushItems` appends a batch and unparks one parked worker; `pushInjectRaw` pushes one item; `popInject`
takes the front ([Executor:500–522](../../LeanIn/Sched/Executor.lean#L500-L522)).
`Runtime.sharedPush` is the shared route as a push function: it pushes into the inject and also wakes the I/O
loop's park ([Runtime/Basic:66–81](../../LeanIn/Runtime/Basic.lean#L66-L81)).
A root normally enters the shared list because no worker owns it; `runFresh` and `run`'s fresh branch are the
exception, firing the root on the calling thread
([Runtime/Basic:33–42](../../LeanIn/Runtime/Basic.lean#L33-L42)).

## Two different shareds

The inject is the scheduler's shared mutable cell. `Shared α` is not that cell: it is a carrier-unbound
computation on the shared route, one that does not belong to a connection's carrier. A caller can hold it and
compose it with the `Monad` instance; `pure`/`Shared.ret` makes a pure shared computation, and `Shared.ofEAsync`
lifts a `Task.EAsync IO.Error α` to `Shared (Except IO.Error α)`. `Shared.repr` is a public field, but its result is
the opaque `Shared.Repr α`; the underlying `Task.Async α` step stays behind the private `Shared.toAsync`
([Net:265–276](../../LeanIn/Runtime/Net.lean#L265-L276),
[284–302](../../LeanIn/Runtime/Net.lean#L284-L302),
[764–771](../../LeanIn/Runtime/Net.lean#L764-L771)).

`EAsync ε α` is `Async (Except ε α)`: the error rides in the value, `bind` short-circuits on `error`, and the
handle is a handle on the failing computation. The task layer gains no new scheduling or resolution law
([Task/Error:14–23](../../LeanIn/Task/Error.lean#L14-L23)).

### From the systems side

Read the pool as a per-worker run queue with a front slot, and the inject as the shared overflow list. A take
spends the local pool decision, at most one steal from another worker's ring, then the inject.

### From the Lean side

`Shared α` is a carrier-unbound computation type; its public surface is `repr : Shared.Repr α`, while the runtime
step is an implementation detail.

## References

The full contracts are in [`docs/interface.md`](../interface.md), the authoring surface is in
[`docs/async-guide.md`](../async-guide.md), and the Tokio comparison is in
[`docs/tokio-map.md`](../tokio-map.md).
