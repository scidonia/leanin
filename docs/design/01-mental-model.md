# 01 — Mental model

The runtime has four ideas to keep apart: the unit of work, the computation that yields, the handle on a spawned computation, and the thread and loop that run a step. The executor holds the first; the task layer defines the next two ([Task/Basic:17–21](../../LeanIn/Task/Basic.lean#L17-L21)); the runtime supplies the last ([Runtime/Basic:10–13](../../LeanIn/Runtime/Basic.lean#L10-L13)). The separation is deliberate: the executor holds `Item`s, and the runtime decides where they run.

A worker is a numbered scheduling slot in the executor — its own queue, its own pinned lane — not a thread; a carrier is the thread that drives a loop ([Executor:379–390](../../LeanIn/Sched/Executor.lean#L379-L390)). In this runtime the two are permanently paired one to one: every dedicated carrier thread owns exactly one worker's slot for as long as it runs, so "worker" and "carrier" read almost interchangeably below — but the index is the scheduling identity an `Item` carries, and the thread is what actually executes it.

## The loop, in one paragraph

Before any of the precise rules: each carrier is a thread running the same loop, over and over. Look for one unit of work; run exactly one step of it; loop again. "Look for work" checks a short, fixed order of places — the carrier's own queue first, then one attempt to grab a single item from another carrier's queue if its own is empty (stealing), then a queue shared by everyone — and if even that comes up empty, the carrier drives its own native I/O loop once (which is also where a socket becoming readable or a timer firing actually turns into work) before it ever truly parks, and a parked carrier only wakes on a scheduler-level signal that there's work again ([06 — I/O and timers](06-io-and-timers.md) has the exact cycle and both wake mechanisms). Running "exactly one step" is what the design counts on to keep the loop non-blocking: a step that *suspends* rather than finishes doesn't hold the carrier hostage — it registers a continuation and hands control straight back to the loop. That's a discipline the step itself has to keep, though, not a guarantee the loop enforces: a step that runs a genuinely blocking action in place blocks that carrier for as long as the action takes, and later sections name exactly when that happens and what the escape hatch is. Either way, a suspended computation lands back on some queue — not necessarily the one it started on, and not necessarily picked up by the same carrier next. Everything from here on fills in this picture's precise rules: which queue is which, how stealing picks a target, what happens when a queue is full, and how a suspended computation finds its way back onto a queue once it's ready to continue.

## The unit of work

An `Item` is one step of some computation, ready to run ([Task/Basic:17–20](../../LeanIn/Task/Basic.lean#L17-L20), [668–680](../../LeanIn/Task/Basic.lean#L668-L680)). It is not a whole computation; it is one firing of a step. It carries an optional token for the computation it belongs to, and one action:

```lean
structure Item where
  cancel : Option Cancel
  act : Nat → IO Unit
```

The action takes the firing worker's index ([Task/Basic:680–685](../../LeanIn/Task/Basic.lean#L680-L685)). The worker that fires a step is that step's current worker, and `act` receives its index ([Task/Basic:684](../../LeanIn/Task/Basic.lean#L684-L684), [714–720](../../LeanIn/Task/Basic.lean#L714-L720)).

The action does not carry a route — the function that decides which queue a continuation lands in. The worker that fires the step supplies it instead. `Item.ofIndexed` is the root shape, whose action reads the firing worker's route; `Item.ofDeferred` is a continuation delivered by another worker, whose action re-binds the waiting computation's context at the index it is fired with ([Task/Basic:671–679](../../LeanIn/Task/Basic.lean#L671-L679)). That is why a child follows the worker that ran its parent, not the worker that spawned it ([Task/Basic:671–679](../../LeanIn/Task/Basic.lean#L671-L679), [1086–1090](../../LeanIn/Task/Basic.lean#L1086-L1090)).

## The computation

`Async α` is a scheduleable computation in continuation-passing style. Its one field is `step`: `step k ctx` runs until it calls `k` with a value or reaches a wait, in which case it registers a continuation and returns ([Task/Basic:982–1000](../../LeanIn/Task/Basic.lean#L982-L1000)). Registering a continuation at a wait does not itself block the thread — that's the whole point, instead of sitting there ([Task/Basic:18–20](../../LeanIn/Task/Basic.lean#L18-L20), [984–988](../../LeanIn/Task/Basic.lean#L984-L988)); a step can still block the thread anyway by running a genuinely blocking `IO` action in place instead of waiting, which `Async.ofIO` below gets into. `bind` composes the continuations, so a resumed computation continues from its suspension point rather than from its beginning ([Task/Basic:1004–1006](../../LeanIn/Task/Basic.lean#L1004-L1006)).

The continuation receives the `Ctx` of the worker that fires the step. `Ctx` is the context built at fire time, and it carries two ways to enqueue a continuation: a local route, back onto the firing worker's own queue, and a shared route, onto the cross-thread shared inject that any worker can take from. A continuation delivered by another worker re-binds its `Ctx` at the firing index, so the rest of the computation re-enqueues through that worker's local route ([Task/Basic:671–679](../../LeanIn/Task/Basic.lean#L671-L679), [990–992](../../LeanIn/Task/Basic.lean#L990-L992)).

A step can read two things from that context, its routes: `Async.push` reads the local route of the running step, and `Async.resumeShared` reads the shared route for a delivery made by a thread that owns no queue ([Task/Basic:1019–1028](../../LeanIn/Task/Basic.lean#L1019-L1028)). Both are read at the step, not captured when the computation was created.

## The handle

`Task α` is a handle, not a thread: it holds a `Join` and a cancellation token ([Task/Basic:1037–1042](../../LeanIn/Task/Basic.lean#L1037-L1042)). A `Join` is a cell — a single slot that starts empty and is written at most once — plus the continuations left by whoever awaited it before the value arrived; it has one lock because the resolver (the computation that finishes it) and the awaiter (the computation waiting) may be different threads ([Task/Basic:899–905](../../LeanIn/Task/Basic.lean#L899-L905)).

`Join.resolve` is the single-writer path and is loud if a second resolution is attempted; `Join.resolveFirst?` is the first-writer path, reporting whether the call won ([Task/Basic:922–956](../../LeanIn/Task/Basic.lean#L922-L956)). Completion uses the first-writer path: `settleCompleted` checks the token's settlement and writes the cell only if it wins ([Task/Basic:1072–1084](../../LeanIn/Task/Basic.lean#L1072-L1084), [1097–1098](../../LeanIn/Task/Basic.lean#L1097-L1098)).

`Async.spawn` creates a cell and a fresh token, enqueues the child's first step through the parent's local route, and returns the handle ([Task/Basic:1086–1105](../../LeanIn/Task/Basic.lean#L1086-L1105)). Awaiting a handle leaves a continuation on the cell when the value is not there; the resolver delivers the waiter as an item on the resolver's route ([Task/Basic:899–920](../../LeanIn/Task/Basic.lean#L899-L920)).

This `Task` is LeanIn's. Under `LeanIn/`, the name shadows core's `_root_.Task`; code that wants the stock one spells it explicitly ([Task/Basic:32–35](../../LeanIn/Task/Basic.lean#L32-L35)).

## Where a step runs

An executor is `Sched.Executor Task.Item cap`; the runtime's `Executor` abbreviation is exactly that ([Runtime/Basic:56–57](../../LeanIn/Runtime/Basic.lean#L56-L57)). It holds items, and the runtime decides where they run ([Runtime/Basic:12–13](../../LeanIn/Runtime/Basic.lean#L12-L13)).

When a worker's own queue — its LIFO slot and its ordinary ring, the pool structure [02 — Sharing](02-sharing.md) explains in full — is empty, it makes one steal attempt: it reaches into exactly one other worker's ring — the next worker round-robin, `(i + 1) % workerCount`, not the busiest one or a random pick — and takes at most one item from the front, never more, before falling back to the shared inject ([Executor:695–709](../../LeanIn/Sched/Executor.lean#L695-L709), [731–740](../../LeanIn/Sched/Executor.lean#L731-L740)). The worker making the attempt is the thief; the one it reaches into is the victim. A victim's LIFO slot is never reachable this way — stealing only ever sees the ring — which is why a thief can disrupt a victim's ring but never its slot.

A carrier is a thread driving a carrier loop. `startCarriers e p` starts `p` dedicated carrier threads, each with its own loop context — `p` is the caller's own choice, not a number the runtime picks (there is no built-in "one per core" helper; a caller wanting that counts its own cores and passes it in). The runtime does not pin a carrier's OS thread to a specific CPU core either — there is no affinity call anywhere in the runtime or the native shim, so which core actually runs a given carrier is left to the OS scheduler. A carrier drives its loop when its executor queue is empty ([Runtime/Basic:15–17](../../LeanIn/Runtime/Basic.lean#L15-L17)). The driver (`run`/`runWith`/`blockOn`) runs worker `0`'s executor loop on the calling thread; `runFresh` gives it a fresh loop, and `runOn` drives a loop the caller already owns ([Runtime/Basic:17–25](../../LeanIn/Runtime/Basic.lean#L17-L25)).

A step runs on the carrier thread that fires it, with that worker's index ([Task/Basic:714–720](../../LeanIn/Task/Basic.lean#L714-L720)). A completion delivered by another worker arrives as an `Item` and re-binds its context at that firing index, so the continuation resumes on the carrier that fires the step, not necessarily the carrier where the wait began ([Task/Basic:714–720](../../LeanIn/Task/Basic.lean#L714-L720), [989–992](../../LeanIn/Task/Basic.lean#L989-L992)). The carrier and its loop are therefore not just where a step starts; they are where the continuation resumes.

## Two representations of async

The word `async` covers two representations, and keeping them apart prevents an overclaim.

The runtime `Async α` is a structure whose one field is a `step` function ([Task/Basic:999–1000](../../LeanIn/Task/Basic.lean#L999-L1000)). This is the continuation-passing layer: control state is represented by a function that receives a continuation.

The `async` command compiles a `do` body into a separate per-function state machine: pure code is inlined, each `await` suspends, control flow becomes transitions between states, and a liveness analysis decides which variables each state carries; a control-flow item — a branching step such as an `if` or `match`, whose arms rejoin into one later state — can hoist the rest into a shared continuation state ([Async:18–25](../../LeanIn/Async.lean#L18-L25), [33–35](../../LeanIn/Async.lean#L33-L35)). The generated machine is data — an inductive of states carrying the live values — plus a generated `step` function that matches on the state ([async-vm:86–99](../async-vm.md#L86-L99), [Async:1014–1033](../../LeanIn/Async.lean#L1014-L1033)). The compiled machine makes the control state explicit, but the runtime `Async` still contains a step function. The distinction is where the control state lives, not a claim that every async path is closure-free.

[07 — Compiled machines](07-compiled-machines.md) follows that transformation: what the compiler emits, the `VM` monad, and the raw delivery the generated states resume through.

`Async.ofIO` lifts an `IO` action into that runtime representation — but not by making it non-blocking. It runs the action inline and hands the result straight to the continuation on the same thread, so a genuinely blocking action passed to it blocks whatever carrier runs that step; `Handler.io` ([08 — Service](08-service.md)) is exactly that case, by design. What keeps most leaf operations non-blocking is a separate mechanism: the action returns fast because the real wait happens elsewhere, and a later completion resumes the continuation through `Ctx.resume`/`resumeShared`, not through another call to `ofIO` ([Task/Basic:1008–1013](../../LeanIn/Task/Basic.lean#L1008-L1013)).

For an action that genuinely has to block — a synchronous `IO` API, a foreign call, CPU-bound work — the runtime's answer is `Runtime.spawnBlocking`, Tokio's `spawn_blocking` under a different name: it submits the action to a `BlockingPool`, a bounded set of dedicated worker threads off the executor's queue entirely, and returns the same `Task.Task α` handle every other spawn produces, so `await`, `Runtime.cancel` and `concurrently` work on a blocking job with no new handle type ([Blocking:10-24](../../LeanIn/Runtime/Blocking.lean#L10-L24), [interface:180](../interface.md#L180-L180)).

### From the systems side

Read a carrier as an event-loop thread and an `Item` as the runnable it takes. The difference from a conventional queue is where the route lives: the runnable receives the firing worker's index, and the runtime builds the route context at fire time rather than storing a queue pointer in the work ([Task/Basic:668–685](../../LeanIn/Task/Basic.lean#L668-L685), [Runtime/Basic:15–25](../../LeanIn/Runtime/Basic.lean#L15-L25)).

### From the Lean side

LeanIn's `Task α` is a `Join` cell plus a `Cancel` token, not core's `_root_.Task`; the name is shadowed only under `LeanIn/` ([Task/Basic:1037–1042](../../LeanIn/Task/Basic.lean#L1037-L1042), [32–35](../../LeanIn/Task/Basic.lean#L32-L35)). The runtime `Async` is a `step` function, while `async` compiles a separate state machine ([Task/Basic:999–1000](../../LeanIn/Task/Basic.lean#L999-L1000), [Async:18–25](../../LeanIn/Async.lean#L18-L25)).

## References

The full contracts are in [`docs/interface.md`](../interface.md); the compiled surface and its engine are in [`docs/async-guide.md`](../async-guide.md) and [`docs/async-vm.md`](../async-vm.md), and [07 — Compiled machines](07-compiled-machines.md) carries the transformation and its measured motivation.
