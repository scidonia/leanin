# 02 — Sharing

The executor schedules at two scales: a pool for each worker, and one shared inject ([Executor:550–595](../../LeanIn/Sched/Executor.lean#L550-L595)). This chapter follows the ordinary path between a worker's pool and the shared list, then the `Shared` computation type, which is a different use of the word “shared.” The owner-only pinned lane — [04 — Pinning](04-pinning.md)'s subject — is a third path; `takeFor` may alternate it with the ordinary one, but its mechanics are not repeated here ([Executor:1601–1635](../../LeanIn/Sched/Executor.lean#L1601-L1635)).

## The worker's pool

A pool is a worker's own bounded FIFO ring plus a one-slot LIFO buffer. Submission appends to the ring while there's room; spawn puts the new task in the slot ([Pool:41–57](../../LeanIn/Sched/Pool.lean#L41-L57), [Pool:181–228](../../LeanIn/Sched/Pool.lean#L181-L228)). Both act on that worker's own pool, not the shared list.

When the ring is full, it does not grow and nothing is dropped: the *older* half stays — intake always appends at the back, so the front half is provably not freshly added — and the *newer* half is evicted as one batch to the shared inject, where any carrier may take it. The item being submitted joins the retained older half rather than going to the inject itself. Spawn's slot displacement uses this exact same rule, so a task the LIFO slot pushes out can overflow too, by the same split ([Pool:195–218](../../LeanIn/Sched/Pool.lean#L195-L218)).

The LIFO slot is served while its allowance lasts. When the allowance is spent with the slot occupied, the slot is cleared for the shared inject before the ring is consulted ([Pool:136–171](../../LeanIn/Sched/Pool.lean#L136-L171)).

The ordinary take runs that pool decision. If it finds no item, it tries one steal from the next worker's ring only when another worker exists, then pops the shared inject ([Executor:1581–1599](../../LeanIn/Sched/Executor.lean#L1581-L1599)). The steal takes one item from the victim's ring and never the LIFO slot ([Executor:1536–1555](../../LeanIn/Sched/Executor.lean#L1536-L1555), [Pool:90–93](../../LeanIn/Sched/Pool.lean#L90-L93)).

When nothing is found, the worker parks only after re-checking its own queue, pinned lane, shared list, local-ready word (set by a foreign maker's push into its own queue) and stopping flag ([Executor:1637–1709](../../LeanIn/Sched/Executor.lean#L1637-L1709)). The operational contracts for queue order, the allowance and the scheduling obligations are in [`docs/interface.md:25–69`](../interface.md#L25-L69), [`docs/interface.md:111–126`](../interface.md#L111-L126), and [`docs/interface.md:160–168`](../interface.md#L160-L168).

## The shared inject

The inject is one cell holding the shared items and the idle bookkeeping, under one lock; the lock order is pool before inject ([Executor:48–57](../../LeanIn/Sched/Executor.lean#L48-L57)).

`Executor.pushItems` appends a batch and unparks one parked worker ([Executor:817–825](../../LeanIn/Sched/Executor.lean#L817-L825)); `pushInjectRaw` pushes one item; `popInject` takes the front ([Executor:916–936](../../LeanIn/Sched/Executor.lean#L916-L936)). `Runtime.sharedPush` is the shared route as a push function: it pushes an accepted item into the inject and, unless the push is accepted from a thread bound to a driving lane of the same executor while carrier teardown depth is 0, runs `Executor.wakeOwnerLanes e` ([Runtime/Basic:95–131](../../LeanIn/Runtime/Basic.lean#L95-L131)). That runs every installed per-worker wake on this executor once, plus the installed public `Executor.setCarrierWake` compatibility/fallback wake when present, so the native-loop parks of this executor's lanes end without waking another executor's loops; `wakeOwnerLoops` remains the process-wide compatibility wake ([Runtime/Basic:79–86](../../LeanIn/Runtime/Basic.lean#L79-L86)). `sharedPush` skips the wake only for an accepted push from a thread bound to a driving lane of the same executor while carrier teardown depth is 0: that lane's driver loop rechecks the shared inject in its `takeFor` loop before parking or entering its native poll (pinned and ordinary queues first; any carrier may take the shared item), and an immediate accept/error resolution in `CarrierLoop.drainAcceptRegs` makes `CarrierLoop.driveOnce` return true before native poll setup so `takeFor` drains the shared continuation first. Off-lane pushes, pushes during active carrier teardown (depth > 0, including a missing depth cell) and refused pushes keep the existing behavior: off-lane and teardown pushes still run the executor's installed lane wakes (or its `setCarrierWake` fallback), and a refusal appends nothing and wakes nothing. A root normally enters the shared list because no worker owns it; `runFresh` and `run`'s fresh branch are the exception, firing the root on the calling thread ([Runtime/Basic:915–964](../../LeanIn/Runtime/Basic.lean#L915-L964)).

## Two different shareds

"Shared" means two different things in this chapter, and keeping them apart matters. The shared inject, above, is the scheduler's queue — a place work waits. `Shared α` is a computation *type* — a kind of value a caller writes code against. A `Shared α` computation is simply one that isn't tied to any one carrier's connection: it can run, or resume, on whichever carrier happens to be free, the way ordinary movable work can — unlike a `Pinned` computation ([04 — Pinning](04-pinning.md)), which is locked to the carrier that owns its connection.

A caller builds one the usual way: `pure`/`Shared.ret` wraps a plain value into a pure `Shared` computation with no failure case, and `Shared.ofEAsync` builds one from a computation that can fail, lifting a `Task.EAsync IO.Error α` into `Shared (Except IO.Error α)`. Composition uses the ordinary `Monad` instance — the same `do`/`bind` as any other computation type here.

What a caller can't do is reach inside one. The one public way out is `Shared.repr` — but its result is the opaque `Shared.Repr α`: no exposed constructor, no field. The underlying `Task.Async α` step a `Shared` computation actually runs stays behind the private `Shared.toAsync`, unreachable from outside this file ([Net:265–276](../../LeanIn/Runtime/Net.lean#L580-L583), [284–302](../../LeanIn/Runtime/Net.lean#L592-L597), [764–771](../../LeanIn/Runtime/Net.lean#L858-L865)).

`EAsync ε α` is a smaller, separate idea: `Async (Except ε α)`, an ordinary async computation whose value happens to be an `Except`. It exists so a failing computation composes the normal way — the error rides along in the value and `bind` short-circuits the chain on `.error` — rather than needing a second failure channel the task layer has to understand specially; the task layer itself gains no new scheduling or resolution law from it ([Task/Error:14–23](../../LeanIn/Task/Error.lean#L14-L23)).

### From the systems side

Read the pool as a per-worker run queue with a front slot, and the inject as the shared overflow list. A take spends the local pool decision, at most one steal from another worker's ring, then the inject.

### From the Lean side

`Shared α` is a carrier-unbound computation type; its public surface is `repr : Shared.Repr α`, while the runtime step is an implementation detail.

## References

The full contracts are in [`docs/interface.md`](../interface.md), the authoring surface is in [`docs/async-guide.md`](../async-guide.md), and the Tokio comparison is in [`docs/tokio-map.md`](../tokio-map.md).
