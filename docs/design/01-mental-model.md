# 01 — Mental model

The runtime has four ideas to keep apart: the unit of work, the computation that yields, the handle on a spawned
computation, and the thread and loop that run a step. The executor holds the first; the task layer defines the
next two ([Task/Basic:17–21](../../LeanIn/Task/Basic.lean#L17-L21)); the runtime supplies the last
([Runtime/Basic:10–13](../../LeanIn/Runtime/Basic.lean#L10-L13)). The separation is deliberate: the executor
holds `Item`s, and the runtime decides where they run.

## The unit of work

An `Item` is one step of some computation, ready to run
([Task/Basic:17–20](../../LeanIn/Task/Basic.lean#L17-L20),
[668–680](../../LeanIn/Task/Basic.lean#L668-L680)).
It is not a whole computation; it is one firing of a step. It carries an optional token for the computation it
belongs to, and one action:

```lean
structure Item where
  cancel : Option Cancel
  act : Nat → IO Unit
```

The action takes the firing worker's index
([Task/Basic:680–685](../../LeanIn/Task/Basic.lean#L680-L685)).
The worker that fires a step is that step's current worker, and `act` receives its index
([Task/Basic:684](../../LeanIn/Task/Basic.lean#L684-L684),
[714–720](../../LeanIn/Task/Basic.lean#L714-L720)).

The action does not carry a route. The worker that fires the step supplies it. `Item.ofIndexed` is the root
shape, whose action reads the firing worker's route; `Item.ofDeferred` is a continuation delivered by another
worker, whose action re-binds the waiting computation's context at the index it is fired with
([Task/Basic:671–679](../../LeanIn/Task/Basic.lean#L671-L679)).
That is why a child follows the worker that ran its parent, not the worker that spawned it
([Task/Basic:671–679](../../LeanIn/Task/Basic.lean#L671-L679),
[1086–1090](../../LeanIn/Task/Basic.lean#L1086-L1090)).

## The computation

`Async α` is a scheduleable computation in continuation-passing style. Its one field is `step`: `step k ctx` runs
until it calls `k` with a value or reaches a wait, in which case it registers a continuation and returns
([Task/Basic:982–1000](../../LeanIn/Task/Basic.lean#L982-L1000)).
It never blocks the thread ([Task/Basic:18–20](../../LeanIn/Task/Basic.lean#L18-L20),
[984–988](../../LeanIn/Task/Basic.lean#L984-L988)).
`bind` composes the continuations, so a resumed computation continues from its suspension point rather than from
its beginning ([Task/Basic:1004–1006](../../LeanIn/Task/Basic.lean#L1004-L1006)).

The continuation receives the `Ctx` of the worker that fires the step. `Ctx` is the context built at fire time: it
supplies the local route and the shared route, and a continuation delivered by another worker re-binds it at the
firing index, so the rest of the computation re-enqueues on that worker's route
([Task/Basic:671–679](../../LeanIn/Task/Basic.lean#L671-L679),
[990–992](../../LeanIn/Task/Basic.lean#L990-L992),
[1019–1028](../../LeanIn/Task/Basic.lean#L1019-L1028)).
`Async.push` reads the local route of the running step; `Async.resumeShared` reads the shared route for a delivery
made by a thread that owns no queue
([Task/Basic:1019–1028](../../LeanIn/Task/Basic.lean#L1019-L1028)).
Both are read at the step, not captured when the computation was created.

## The handle

`Task α` is a handle, not a thread: a `Join` — the result cell inside the handle — and a cancellation token
([Task/Basic:1037–1042](../../LeanIn/Task/Basic.lean#L1037-L1042)).
The `Join` holds the value once there, plus the continuations left by whoever awaited it; it has one lock because
the resolver (the computation that finishes it) and the awaiter (the computation waiting) may be different
threads ([Task/Basic:899–905](../../LeanIn/Task/Basic.lean#L899-L905)).

`Join.resolve` is the single-writer path and is loud if a second resolution is attempted; `Join.resolveFirst?` is
the first-writer path, reporting whether the call won
([Task/Basic:922–956](../../LeanIn/Task/Basic.lean#L922-L956)).
Completion uses the first-writer path: `settleCompleted` checks the token's settlement and writes the cell only if
it wins ([Task/Basic:1072–1084](../../LeanIn/Task/Basic.lean#L1072-L1084),
[1097–1098](../../LeanIn/Task/Basic.lean#L1097-L1098)).

`Async.spawn` creates a cell and a fresh token, enqueues the child's first step through the parent's local route,
and returns the handle
([Task/Basic:1086–1105](../../LeanIn/Task/Basic.lean#L1086-L1105)).
Awaiting a handle leaves a continuation on the cell when the value is not there; the resolver delivers the waiter
as an item on the resolver's route ([Task/Basic:899–920](../../LeanIn/Task/Basic.lean#L899-L920)).

This `Task` is LeanIn's. Under `LeanIn/`, the name shadows core's `_root_.Task`; code that wants the stock one
spells it explicitly ([Task/Basic:32–35](../../LeanIn/Task/Basic.lean#L32-L35)).

## Where a step runs

An executor is `Sched.Executor Task.Item cap`; the runtime's `Executor` abbreviation is exactly that
([Runtime/Basic:56–57](../../LeanIn/Runtime/Basic.lean#L56-L57)).
It holds items, and the runtime decides where they run
([Runtime/Basic:12–13](../../LeanIn/Runtime/Basic.lean#L12-L13)).

A carrier is a thread driving a carrier loop. `startCarriers` starts dedicated carrier threads, each with its own
loop context; the carrier drives the loop when its executor queue is empty
([Runtime/Basic:15–17](../../LeanIn/Runtime/Basic.lean#L15-L17)).
The driver (`run`/`runWith`/`blockOn`) runs worker `0`'s executor loop on the calling thread; `runFresh` gives it
a fresh loop, and `runOn` drives a loop the caller already owns
([Runtime/Basic:17–25](../../LeanIn/Runtime/Basic.lean#L17-L25)).

A step runs on the carrier thread that fires it, with that worker's index
([Task/Basic:714–720](../../LeanIn/Task/Basic.lean#L714-L720)).
A completion delivered by another worker arrives as an `Item` and re-binds its context at that firing index, so
the continuation resumes on the carrier that fires the step, not necessarily the carrier where the wait began
([Task/Basic:714–720](../../LeanIn/Task/Basic.lean#L714-L720),
[989–992](../../LeanIn/Task/Basic.lean#L989-L992)).
The carrier and its loop are therefore not just where a step starts; they are where the continuation resumes.

## Two representations of async

The word `async` covers two representations, and keeping them apart prevents an overclaim.

The runtime `Async α` is a structure whose one field is a `step` function
([Task/Basic:999–1000](../../LeanIn/Task/Basic.lean#L999-L1000)).
This is the continuation-passing layer: control state is represented by a function that receives a continuation.

The `async` command compiles a `do` body into a separate per-function state machine: pure code is inlined, each
`await` suspends, control flow becomes transitions between states, and a liveness analysis decides which variables
each state carries; a control-flow item can hoist the rest into a shared continuation state
([Async:18–25](../../LeanIn/Async.lean#L18-L25),
[33–35](../../LeanIn/Async.lean#L33-L35)).
The generated machine is data — an inductive of states carrying the live values — plus a generated `step` function
that matches on the state
([async-vm:86–99](../async-vm.md#L86-L99),
[Async:1014–1033](../../LeanIn/Async.lean#L1014-L1033)).
The compiled machine makes the control state explicit, but the runtime `Async` still contains a step function, and
`Async.ofIO` lifts an `IO` action into that representation
([Task/Basic:1008–1013](../../LeanIn/Task/Basic.lean#L1008-L1013)).
The distinction is where the control state lives, not a claim that every async path is closure-free.

### From the systems side

Read a carrier as an event-loop thread and an `Item` as the runnable it takes. The difference from a conventional
queue is where the route lives: the runnable receives the firing worker's index, and the runtime builds the route
context at fire time rather than storing a queue pointer in the work
([Task/Basic:668–685](../../LeanIn/Task/Basic.lean#L668-L685),
[Runtime/Basic:15–25](../../LeanIn/Runtime/Basic.lean#L15-L25)).

### From the Lean side

LeanIn's `Task α` is a `Join` cell plus a `Cancel` token, not core's `_root_.Task`; the name is shadowed only
under `LeanIn/` ([Task/Basic:1037–1042](../../LeanIn/Task/Basic.lean#L1037-L1042),
[32–35](../../LeanIn/Task/Basic.lean#L32-L35)).
The runtime `Async` is a `step` function, while `async` compiles a separate state machine
([Task/Basic:999–1000](../../LeanIn/Task/Basic.lean#L999-L1000),
[Async:18–25](../../LeanIn/Async.lean#L18-L25)).

## References

The full contracts are in [`docs/interface.md`](../interface.md), and the compiled surface and its engine are in
[`docs/async-guide.md`](../async-guide.md) and [`docs/async-vm.md`](../async-vm.md). This chapter builds the
model; the references carry the interfaces.
