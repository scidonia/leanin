# Glossary

The table defines each term at the level the series uses it. The LeanIn term column names the declaration or
interface that carries the concept; the source links point into the current tree.

| Concept | LeanIn term | systems analogue | why |
|---|---|---|---|
| Executor | `Sched.Executor` | runtime scheduler / thread-pool state | Holds the per-worker scheduling state plus the shared cell used for parking and waking ([Executor:379–394](../../LeanIn/Sched/Executor.lean#L379-L394)). |
| Worker | worker index / `Sched.Pool` | scheduler slot | A numbered position in an executor, with its own ordinary queue and its own owner-only lane ([Executor:379–390](../../LeanIn/Sched/Executor.lean#L379-L390)). |
| Carrier | carrier thread / `Io.CarrierLoop` | thread driving a loop | A thread that drives a carrier loop; `startCarriers` supplies dedicated threads, while `run`/`runWith`/`blockOn` can drive worker `0` on the calling thread and `runOn` drives a caller-owned loop ([Runtime/Basic:15–25](../../LeanIn/Runtime/Basic.lean#L15-L25), [Runtime/Basic:452–469](../../LeanIn/Runtime/Basic.lean#L452-L469), [Runtime/Basic:758–804](../../LeanIn/Runtime/Basic.lean#L758-L804)). |
| Carrier loop | `Io.CarrierLoop` | event loop / reactor | The per-carrier loop context holding connections, stalled reads, timers and the wheel, signals and connect tokens; only its owner drives it ([Io:1142–1148](../../LeanIn/Runtime/Io.lean#L1142-L1148)). |
| Item | `Task.Item` | runnable step / job | One step of a computation that is ready to run; the executor's queues hold these ([Task/Basic:17–20](../../LeanIn/Task/Basic.lean#L17-L20)). |
| Async computation | `Task.Async α` | coroutine / state machine | A `step` function that either finishes with a value or registers the rest of the computation as a continuation and returns without blocking ([Task/Basic:982–988](../../LeanIn/Task/Basic.lean#L982-L988)). |
| Compiled machine | `async def` / generated `run` | generated state machine | The per-function state machine the `async` compiler emits from a `do` body; `await` suspensions become states, a liveness analysis decides which variables each state carries, and control flow can hoist the rest into a shared continuation state ([Async.lean:18–25](../../LeanIn/Async.lean#L18-L25), [Async.lean:33–35](../../LeanIn/Async.lean#L33-L35)). |
| Task handle | `Task.Task α` | join handle / future handle | The handle for a spawned computation: a cell where its value lands and a cancellation token ([Task/Basic:1037–1042](../../LeanIn/Task/Basic.lean#L1037-L1042)). |
| Spawn | `Async.spawn` | spawn a task | Enqueues a child's first step for a worker and returns its handle ([Task/Basic:1099–1105](../../LeanIn/Task/Basic.lean#L1099-L1105)). |
| Await | `Async.await` | await / join | Returns the value if the cell already holds it; otherwise registers the waiting continuation ([Task/Basic:1146–1149](../../LeanIn/Task/Basic.lean#L1146-L1149)). |
| Worker queue | `Sched.Pool.ring` | per-thread run queue | The worker's own ordinary FIFO ring, separate from the shared inject ([Pool:44–47](../../LeanIn/Sched/Pool.lean#L44-L47), [Executor:19–25](../../LeanIn/Sched/Executor.lean#L19-L25)). |
| LIFO slot | `Pool.lifo` | local run-queue slot | A one-slot LIFO buffer served before the ordinary ring; `Priority.high` requests this placement, not the slot itself, and it promises nothing about when work runs ([Pool:44–47](../../LeanIn/Sched/Pool.lean#L44-L47), [Runtime/Basic:59–64](../../LeanIn/Runtime/Basic.lean#L59-L64)). |
| Shared inject | `Executor.pushInject` / `Runtime.sharedPush` | global run queue | The shared list for work with no owning worker and for overflow; `pushInject` is the Sendable push, `sharedPush` is the runtime's route, and `pushItems` appends one batch and unparks one parked carrier ([Task/Send:75–78](../../LeanIn/Task/Send.lean#L75-L78), [Runtime/Basic:33–35](../../LeanIn/Runtime/Basic.lean#L33-L35), [Runtime/Basic:71–73](../../LeanIn/Runtime/Basic.lean#L71-L73), [Executor:500–509](../../LeanIn/Sched/Executor.lean#L500-L509)). |
| Steal | `Executor.stealInto` | work stealing | When the ordinary take finds no item, the worker makes one steal attempt from another worker's ordinary queue; the owner-only lane is not stealable ([Executor:695–709](../../LeanIn/Sched/Executor.lean#L695-L709), [Executor:731–740](../../LeanIn/Sched/Executor.lean#L731-L740), [Executor:526–528](../../LeanIn/Sched/Executor.lean#L526-L528)). |
| Park | `Executor.park` | idle thread blocking | When the worker's queue holds nothing, it re-checks the shared list, pinned readiness and stopping flag; it records a park and waits only when those are clear and the executor is not stopping ([Executor:790–805](../../LeanIn/Sched/Executor.lean#L790-L805)). |
| Route | `Ctx.resume` / `Ctx.routeAt` | enqueue target | The function a step uses to enqueue a continuation; it is read from the worker that fires the step, not captured at spawn ([Runtime/Basic:27–35](../../LeanIn/Runtime/Basic.lean#L27-L35), [interface:132–137](../interface.md#L132-L137)). |
| Pinned lane | `LeanIn.Sched.PinnedLane` | thread-affine queue | A private, second per-worker queue for work that must stay with that worker; its entries never enter the ring, the LIFO slot, the shared inject, a flush, or a thief's reach ([Executor:284](../../LeanIn/Sched/Executor.lean#L284), [Executor:274–276](../../LeanIn/Sched/Executor.lean#L274-L276), [Executor:524–528](../../LeanIn/Sched/Executor.lean#L524-L528)). |
| Shared route | `Ctx.resumeShared` / `sharedPush` | cross-thread wake | The inject route for a delivery that records no owner; a delivery with a recorded owner takes that owner's lane instead, and the interface names the four exceptions ([Task/Basic:802–806](../../LeanIn/Task/Basic.lean#L802-L806), [interface:137–146](../interface.md#L137-L146)). |
| Pinned connection | `Runtime.PinnedConn` | connection-affine handle | An opaque token for an accepted connection with owner-only operations; a crossing awaited with `Pinned.awaitShared` can resume its continuation on the accepting carrier ([pinned-conn:3–9](../pinned-conn.md#L3-L9), [pinned-conn:44–55](../pinned-conn.md#L44-L55), [Net:335–338](../../LeanIn/Runtime/Net.lean#L335-L338)). |
| Pinned computation | `Pinned` | thread-affine computation | A computation that runs on a connection's owning carrier; a `PinnedConn` handler is a `Pinned Unit` ([Net:171–192](../../LeanIn/Runtime/Net.lean#L171-L192), [pinned-conn:3–9](../pinned-conn.md#L3-L9)). |
| Shared computation | `Shared` | cross-carrier computation | A computation on the shared route, not owned by a connection's carrier ([Net:265–276](../../LeanIn/Runtime/Net.lean#L265-L276)). |
| Channel | `Task.Sync.Channel` | bounded mailbox | A bounded mailbox whose send parks while full and receive parks while empty and open; a waiter registered by the runtime wakes on its recorded owner, while one registered outside the runtime wakes on the shared route ([Task/Sync:228–231](../../LeanIn/Task/Sync.lean#L228-L231), [channels:14–20](../channels.md#L14-L20), [channels:54–61](../channels.md#L54-L61)). |
| Cancellation token | `Task.Cancel` | cancellation token | The token in a handle; cancellation sets it, and every step and registration of the computation is attributed to it ([Task/Basic:1037–1042](../../LeanIn/Task/Basic.lean#L1037-L1042), [Task/Basic:1044–1050](../../LeanIn/Task/Basic.lean#L1044-L1050)). |
| Settle | `Join.resolveFirst?` / `Task.cancelCore` | first-wins completion | Completion and cancellation race for the token's settlement; `Join.resolveFirst?` lets only the first writer write the cell, and cancellation claims the same settlement ([Task/Basic:938–956](../../LeanIn/Task/Basic.lean#L938-L956), [Task/Basic:1044–1056](../../LeanIn/Task/Basic.lean#L1044-L1056)). |
| Wheel | `CarrierLoop.wheel` / `WheelTimer` | ordered timer store | The loop's internal/private ordered timer store, a `Std.TreeMap` from deadline to timers; the carrier moves pending timers into it and `CarrierLoop.driveOnce` fires or retires them ([Io:768–792](../../LeanIn/Runtime/Io.lean#L768-L792), [Io:1163–1167](../../LeanIn/Runtime/Io.lean#L1163-L1167), [Io:2256–2291](../../LeanIn/Runtime/Io.lean#L2256-L2291)). |
| Service | `Async.Service` | request service | A request/response shell; `accept` takes a `Req` and the handler receives `Accepted (Request Req)` ([Service:433–434](../../LeanIn/Async/Service.lean#L433-L434), [Service:80–92](../../LeanIn/Async/Service.lean#L80-L92), [Service:195–205](../../LeanIn/Async/Service.lean#L195-L205)). |
| Model | `LeanIn.Model` | specification / reference model | The pure product/specification: `LeanIn.Model.Scheduler` is the mechanism and `LeanIn.Model.Service` the service specification; current refinement is not claimed, and operation correspondence is only argued ([Model/Service:8–14](../../LeanIn/Model/Service.lean#L8-L14), [Model/Service:32–37](../../LeanIn/Model/Service.lean#L32-L37), [proof-strategy:202,223–227](../proof-strategy.md#L202-L227), [interface:689–727](../interface.md#L689-L727)). |
| Refinement | `Impl.op ⊑ Model.op` | observational equivalence | The requirement that an implementation operation be observationally indistinguishable from its model operation under some interleaving ([interface:647–655](../interface.md#L647-L655)). |
| Law | interface obligations | correctness property | A property stated at the interface: the model's FIFO order ([interface:35–39](../interface.md#L35-L39), [Pool:41–47](../../LeanIn/Sched/Pool.lean#L41-L47)), with correctness obligations kept distinct from scheduling policy ([interface:158–165](../interface.md#L158-L165)). |
| Axiom / trusted base | `LeanIn.Theory.Bridge` | trusted assumption | A statement assumed rather than proved; the bridge declares the native-operation contracts as axioms, and explicit assumptions (hypotheses) such as `Rep.NonAliasing` are separate ([Bridge:16–23](../../LeanIn/Theory/Bridge.lean#L16-L23)). `#print axioms` reports dependencies, not hypotheses ([Bridge:465–467](../../LeanIn/Theory/Bridge.lean#L465-L467)). |

**`Service` is not `serveShared`.** `Service` is the `Req`-accepting shell above;
`Runtime.serveShared` is the TCP connection route whose body takes a `Conn`
([Net:1796–1799](../../LeanIn/Runtime/Net.lean#L1796-L1799)).

### From the systems side

The systems comparison is structural: read the executor against Tokio's multi-thread scheduler and the carrier
loop against libuv ([tokio-map:21–27](../tokio-map.md#L21-L27), [README:69–70](../../README.md#L69-L70)).

### From the Lean side

The Lean reading is type-level: the runtime's names are structures and functions, and its laws are stated at the
interface over a model ([Task/Basic:982–1042](../../LeanIn/Task/Basic.lean#L982-L1042), [interface:151–165](../interface.md#L151-L165)).

## Reference pages

The full contracts and limits are in [`docs/interface.md`](../interface.md), [`docs/pinned-conn.md`](../pinned-conn.md),
[`docs/transport.md`](../transport.md), [`docs/async-guide.md`](../async-guide.md),
[`docs/async-vm.md`](../async-vm.md), and [`docs/proof-strategy.md`](../proof-strategy.md); this page only fixes
the vocabulary.
