# Writing a server with `async`

`async` compiles a `do`-notation body into a state machine that runs on the runtime's carriers and event loop. Every `await` on a classified effect becomes a suspension: the machine's state is a constructor holding its live values, the effect parks, and the completion resumes the state on a carrier. Nothing here needs a stock `Task`, a `Std.Http.Server` connection loop, or a continuation-passing rewrite by hand.

This page describes the compiled surface on `main`, including the result-bearing declarations added after `v0.2.0`. The `v0.2.0` tag carries the effect and failure-policy repairs but not `async def`; the assessment of the surface, and the items still open, is [`notes/LeanIn_Authoring_Surface_Handoff.md`](notes/LeanIn_Authoring_Surface_Handoff.md). Every command below was run.

## The shape

The declaration form is `async def name (c : C) … : T := do …`, optionally preceded by a doc comment and a `private` or `public` visibility modifier in that order (for example `private async def name …`), with an optional `raises E` clause before `:=` selecting the machine family's raise type. The visibility modifier applies to the authored declaration and its generated family (`name.St`, `name.step`, `name.run`, the internal `name.runWithAbort`, the entry `name`, `name.spawn`, `name.spawnAwait`), while an unmodified declaration keeps the ambient module/`public section` visibility. Without `raises`, the entry `name` returns `Task.EAsync IO.Error T`; with `raises E` it returns `Task.EAsync E T`. The compiler generates the internal runner and its completion. There is no author-written `onDone`.

```lean
async def readSeven (src : LeanIn.Runtime.Conn) : ByteArray := do
  let chunk := await (LeanIn.Runtime.Io.recvRaw src 7)
  return chunk
```

The generated public runner is `name.run`; it takes a `LeanIn.Async.CompletionOf ε T` (`done` and `fail`) after the authored parameters, where `ε` is the machine family's raise type (`IO.Error` when `raises` is omitted; `Completion T` is then the abbrev `CompletionOf IO.Error T`), and seeds the internal abort destination with `AbortDestination.unscoped`. The generated internal `name.runWithAbort` takes the same completion plus an `AbortDestination` (`IO.Error → IO Unit`); every generated state carries `__asyncDone : CompletionOf ε T` and `__asyncAbort : LeanIn.Async.AbortDestination` beside the authored parameters. The abort destination is distinct from `CompletionOf.fail` and is never mapped into `ε`; the native abort source is a transport failure delivered by a compiled `LeanIn.Async.Op.read`/`Op.send`/`Op.sendAll` operation, which invokes the state's `__asyncAbort` directly and bypasses typed catch handlers and `CompletionOf.fail`. The observation surface is the existing `CompletionOf` + `AbortDestination` pair passed to `runWithAbort`, with no new public observer type; the ready and parked raise-versus-abort observations and cleanup once before settlement are pinned by `tests/native-abort-contract.md` (NA1–NA3). Compiled `spawn`/`spawnAwait` calls inherit the caller's destination through the generated internal `spawnWithAbort`/`spawnAwaitWithAbort`, while public `spawn`/`spawnAwait` keep their signatures and seed `AbortDestination.unscoped` for direct callers. A compiled machine writes `await (name.run …)` to call another; the classifier resolves that await to the callee's internal `name.runWithAbort`, filling the completion record with the caller's continuation and failure route and passing the caller state's `__asyncAbort` — no cell, no carrier hop — so the caller sees the result `T`, not an `Except`. A machine-call await shares the caller's raise type: a callee declaring a different raise type is refused at the await.

- The first parameter after the name is the **carried value** — a connection for a connection loop, a listener for an accept loop — and its declared type is the type the generated `step` and `run` take.
- The remaining parameters are threaded through the machine's states. A parameter the body does not rebind keeps its value across `recurse`; one bound by `let … := await …` advances.
- A machine ends a path in `recurse` (re-entering with the current fields), `halt`, a close, `return`, or `throw`. The compiler rejects a path that can fall off the end.
- `try B catch e => H` (or `catch _ => H`) is control flow over the failure channel: it catches a `throw` or await fail-slot delivery raised in `B`, runs `H` with `e : ε`, then continues after the `try`. A `throw` in `H` re-raises, nested `try`s shadow within their body, and a `throw` in a `close` tail stays terminal and is not caught (a `try` inside the tail is refused).
- The receiver and size written in the `await` are the ones lowered. `await (Io.recvRaw src 7)` reads at most seven bytes from `src`; it is not rewritten to the machine's carried connection or to a default size.
- A send's result is `Except IO.Error Unit`: `let r := await (Io.sendRaw c bs)` binds it, and `await (Io.sendRaw c bs)` discards it and continues. Binding changes what the body can inspect, not whether the path runs.
- Layouts are otherwise not observable.

## Result-bearing declarations

`async def name (c : C) … : T := do …` (with optional `raises E`, and optionally preceded by a doc comment and a `private` or `public` visibility modifier in that order) is the compiler-owned-result form. The entry `name` returns `Task.EAsync ε T` (`IO.Error` without `raises`, `E` with it); `return e` delivers `.ok e` through a generated completion parameter the author never names. The public `name.run` takes a `LeanIn.Async.CompletionOf ε T` — `done` and `fail`, with `Completion T` the `IO.Error` abbrev — and the generated internal `name.runWithAbort` takes the same completion and an `AbortDestination`; the public `name.run` seeds `__asyncAbort` with `AbortDestination.unscoped`, while a direct machine-call await inherits the caller's `__asyncAbort` through `runWithAbort`. Compiled `spawn`/`spawnAwait` calls inherit the caller's destination through generated internal `spawnWithAbort`/`spawnAwaitWithAbort`; public `spawn`/`spawnAwait` keep their signatures and seed `AbortDestination.unscoped` for direct callers. A call `await (name.run c …)` keeps the payload `T`, and a failure from the callee is delivered to the caller's own failure channel; the callee must share the caller's raise type `ε`. `name.spawn push …` yields a `RawCell (Except ε T)`.

A result-bearing declaration is called from `IO` or from `Runtime.run`, and from a compiled machine with `await (name.run …)`; the result payload is `T`, not `Except`. An uncaught `throw` is delivered as `.error` and ends the path; a `try`/`catch` body catches a failure in its extent before it reaches the fail channel. A path that never reaches `return`, `throw`, or another terminal never resolves.

```lean
async def immediate (u : Unit) : Nat := do
  return 42

async def afterTimer (u : Unit) (clock : LeanIn.Runtime.Clock) : Nat := do
  let slept : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 5)
  return 43
```

`tests/async-result.sh` runs an immediate return and a return after a timer. Results, `return`, machine-to-machine calls and compiler-owned failure delivery are present; the typed-raise and `try`/`catch` surface is pinned by `tests/vm-errors-contract.md` (VE4–VE11: VE5–VE7 typed-raise/try-catch behavior and arm-count collapse, VE8–VE10 compiled/reference raise pairing, VE11 emitted internal abort route).

## Completion callbacks

A body may declare a completion callback at its top level as `callback <name> : <R> := do …` and invoke it in await position as `await (callback <name>)`. The enclosing body or another declared callback may invoke it: a declared callback body may invoke another declared callback acyclically via `await (callback <name>)`, kept callbacks are emitted in dependency order, a cycle among declared callbacks is refused with a named diagnostic, and each callback's captures close over the callbacks it invokes. The declaration is a top-level item of the `async def` (not inside `if`, `match`, loops or `try`), the invocation takes no arguments, and the bound value has the callback's declared result type `R`. The callback body has no `raises` clause and shares the enclosing declaration's raise type `ε`: an awaited machine of another raise family is refused with a diagnostic naming the callback, the enclosing declaration, the callee and both raise types, and a `throw` of another type fails against the callback's `ε → IO Unit` fail continuation.

A callback whose node is kept (exported, multi-use, using `recurse`/`halt`, over a positive merge bound, or compiled with `computedInlining` false) compiles to its own machine family `<parent>.<name>.St`, `<parent>.<name>.step` and `<parent>.<name>.run`, with the enclosing declaration's visibility. An unexported callback with one syntactic invocation site, no `recurse` or `halt` and a state count within the merge bound is compiled into the enclosing machine's `St`/`step` states by the computed inlining policy: no separate callback family or `.run` call is emitted, its captures are bound as caller scope values, and its returns, throws and transport aborts route through the caller's continuations and `__asyncAbort`. A kept callback's state 0 carries the enclosing declaration's authored parameters that the callback body or its declared result type uses (and that the callbacks it invokes or the types of its captures depend on) in authored order, then direct continuations `__asyncDone : R → IO Unit`, `__asyncFail : ε → IO Unit` and `__asyncAbort : LeanIn.Async.AbortDestination`. There is no `CompletionOf` cell in the callback family or at the invocation site, and the callback emits no `name` entry, `spawn`, `spawnAwait` or `runWithAbort`; `await (callback <name>)` calls `<parent>.<name>.run` directly with the connection, the current capture values, the done and fail continuations, and the enclosing `__asyncAbort`. The carried connection is the callback machine's step parameter rather than a capture, and capturing an enclosing local binding is refused. Constructors and fields are internal layout.

**Inlining options.** The compiler options are `LeanIn.Async.reportInlining` (Bool, default false), `LeanIn.Async.computedInlining` (Bool, default true), `LeanIn.Async.mergeBound` (Nat, default 0 = no bound applied) and `LeanIn.Async.pruneDeadCaptures` (Bool, default false), set with `set_option LeanIn.Async.<name> <value> in` or `lake env lean -D LeanIn.Async.<name>=<value>`. They are compiler diagnostic and policy options, not effect verbs or attributes: no awaitability table row changes and no `@[inline_machine]` attribute exists. An unexported callback with one syntactic invocation site, no `recurse`/`halt` and a state count within the bound is inlined into the caller's state machine; exported callbacks are roots kept, and multi-use, unsafe-terminator and over-bound callbacks are kept with separate families. `reportInlining true` emits deterministic `async-inlining|kind=graph|...`, `async-inlining|kind=node|...` and `async-inlining|kind=policy|...` records with decisions and reasons `single-use-local`, `exported-root`, `multi-use`, `unsafe-terminator`, `merge-bound-exceeded` and `policy-disabled`; `computedInlining false` keeps every callback for measurement. `pruneDeadCaptures false` (default) retains threaded captures in every state as the documented threaded-parameter cost; opt-in `true` drops a dead threaded capture from states of a family whose body has no `recurse`, while a recursion family retains it. The measured decisions and records are in `docs/PERFORMANCE.md` §11.

A Process.reap-shaped callback — wait on the publication join, cancel and await an internal task, read the slot, and throw a typed teardown failure when a handle was delivered — is expressible as declared code:

```lean
async def reapHost (c : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (pubCell : LeanIn.Task.Join (Option (LeanIn.Task.Task Unit)))
    (slot : IO.Ref (Option Handle)) (rec : Recorder) : Unit raises SessionError := do
  callback reap : Unit := do
    let published : Option (LeanIn.Task.Task Unit) := await
      (LeanIn.Async.awaitOp push (joinAwait pubCell))
    match published with
    | none => return ()
    | some task =>
      let _join : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO (rec.note "join-wait" "published-task")))
      let _cancel : String := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO do
          LeanIn.Task.Task.cancel task push ()
          rec.note "task-cancel" "requested"))
      let _settled : Unit := await (LeanIn.Async.awaitOp push (joinAwait task.cell))
      let handle? : Option Handle := await (LeanIn.Async.awaitOp push
        (LeanIn.Task.Async.ofIO slot.get))
      match handle? with
      | none => return ()
      | some _ => throw SessionError.teardownRefused
  await (callback reap)
  let _hostDone : String := await (LeanIn.Async.awaitOp push
    (LeanIn.Task.Async.ofIO (rec.note "host-done" "completed")))
  return ()
```

`tests/machine-composition-contract.md` (MC1, MC2) pairs this compiled shape against a hand-written reference CPS body through `tracePair` with byte-identical traces and equal arm counts; MC3–MC7 pin the generated declarations, raise sharing, refusals and acyclic callback-to-callback pairing. Computed inlining compiles eligible unexported single-use callbacks into the enclosing machine and is pinned by `tests/machine-inlining-contract.md` (MI1-MI6), including the Process.reap-shaped two-wrapper pairing against the reference CPS form; exported and multi-use callbacks keep their separate families. `Process.withSpawn`/`Process.withSpawnPinned` still keep their CPS `reap`, and compiled bracket/finalizer integration and cleanup policy remain unimplemented.

## The effect set

These are the forms that compile. Anything else in `await` position is rejected with `async: unsupported effect`. The naming convention (plain verbs, the machine-direct `_Raw` leaves, and `WithCompletion` forms) and the full per-verb awaitability table are stated once in [the interface page](interface.md#naming-and-awaitability).

| form                                                    | resumes with                                      |
| ------------------------------------------------------- | ------------------------------------------------- |
| `Io.recvRaw c size` / `Io.recvRaw c`                    | `ByteArray` (end of stream closes the connection) |
| `Io.recvTimeoutRaw c clock.schedule d size`             | `Option (Option ByteArray)`                       |
| `Io.sendAllRaw c chunks` / `Io.sendRaw c bs`            | `Except IO.Error Unit`                            |
| `Io.closeRaw c`                                         | `Bool` (whether the loop accepted the close)      |
| `Io.sleepRaw sched d`                                   | `Unit`                                            |
| `Io.acceptRaw l push`                                   | `Except IO.Error Conn`                            |
| `Foo.run c …`                                           | the callee machine's continuation payload         |
| `Foo.spawn push c …`                                    | `RawCell payload` (the child's completion handle) |
| `Foo.spawnAwait push c …`                                | the callee machine's result (no handle, no cell)  |
| `callback <name>` (declared in the same body)           | the callback's declared result type `R`           |
| `RawCell.await h`                                       | the cell's value                                  |
| `RawCell.new` / `RawCell.resolve cell v`                | `RawCell α` / `Unit`                              |
| `VM.selectRaw h0 h1`                                    | `Nat × α` (the winning index and value)           |
| `LeanIn.Runtime.timerRaw push clock d cancel cell v`     | the retirement action (`IO Unit`)                 |
| `LeanIn.Runtime.timeoutRaw push clock d body`            | `Option α` (α from the body's mapping)            |
| `VM.runAsync m`                                         | the interpreted machine's result                  |
| `LeanIn.Async.Machine.awaitOp` / `LeanIn.Async.awaitOp` | the selected `Awaitable` result type              |

A machine call's source spelling `await (Foo.run c …)` lowers to the callee's internal `runWithAbort` with the caller's completion record (`done` as the caller's continuation, `fail` as the caller's failure route) and the caller state's `__asyncAbort` as its last argument — no cell, no carrier hop — so both machines' state layouts stay in that one call. The public `run` keeps the `CompletionOf` signature and seeds `AbortDestination.unscoped`; compiled `spawn` and `spawnAwait` calls inherit the caller's destination: they target the generated internal `spawnWithAbort`/`spawnAwaitWithAbort` with the caller's `__asyncAbort`, while public `spawn`/`spawnAwait` keep their signatures and delegate with `AbortDestination.unscoped` for direct callers. A child transport abort reaches the inherited destination directly and bypasses the parent's typed catch handlers (the spawn cell is not resolved on an abort). `spawn` hands back a `RawCell`, and `RawCell.await` on it is the join. `spawnAwait` spawns one child through the executor's inject and awaits it — concurrent start, raw resume: the child's terminal step calls the parent's own continuation, so each `spawnAwait` suspends the parent until that child completes and the await order binds the composed result (SC28). The concurrent fan-out is `spawn` + `RawCell.await`/`selectRaw`, and a wider set — machine completions against a deadline — is the shared first-wins `RawCell` with `LeanIn.Runtime.timerRaw` as a direct arm (SC30).

The machine handed to `VM.runAsync` may be a `VM.requestScope`: the await then yields that machine's `OutcomeOf ε` (with `Outcome` the `IO.Error` abbrev) — a value, an ordinary error of the machine's raise type, or a transport abort whose reason stays `IO.Error` — and the caller matches on the three cases. The scope is inside the machine, so the compiled form is still the same syntactic `VM.runAsync m` and the compiler needs no new effect (D23). The scoped-service checks (`tests/scope-cancel.sh`, `tests/drain-deadline.sh`, `tests/stop-deadline.sh`) are what exercise it now that the HTTP driver that first put it to work is gone.

### Awaiting an operation from another package

The neutral effect for awaiting a pending computation is `LeanIn.Async.Machine.awaitOp push op`. It delegates to `LeanIn.Async.Machine.Awaitable ρ op α`: the instance supplies route `ρ`, starts `op`, and delivers result `α` to the generated continuation. The preserved `LeanIn.Async.awaitOp push op` spelling selects the LeanIn `Task.Async` adapter; with `LeanIn.Task.EAsync ε α`, the continuation receives `Except ε α`. Both forms lower to the same machine effect.

**Pinned-body machines.** A compiled machine whose carried first parameter's declared type resolves to `LeanIn.Runtime.PinnedConn` (for example `async def handler (c : LeanIn.Runtime.PinnedConn) …`) is a pinned-body machine. The classifier still accepts the same syntactic await forms, but its lowering is pinned-only: op-route awaits, spawn joins and spawn-awaits emit `(LeanIn.Runtime.PinnedConn.route c)`'s helper fields — `awaitOp`, `commitStart`, `commitStart2` — instead of `Machine.awaitOp`, `RawCell.await` and the plain `spawnAwaitWithAbort` call. Each helper registers a closed settlement item under the connection owner-stop capability before starting; the operation helper builds the operation context from the per-run bound owner-lane context when present (fresh cancel token, empty ambient `Local`, source push as its internal route; otherwise the connection's owner-wake route without claiming a firing identity or stop capability), and each helper commits the caller's continuation — and, for spawn-await, its typed-fail continuation — as an item on the connection owner lane. Internal delivery work, child steps and child completion callbacks may run on the completing carrier; awaiting is pinned (the first user-visible effect of the resumed caller, including typed handler entry, a trace/log action and a cleanup registration, runs on the owner lane), and no all-on-lane promise is made. A refused registration settles the awaiting body once inline through its abort destination with the stable closed error, while a stop that takes the registration invokes it once on the owner lane; a refused commit or late completion runs no caller code on the completing carrier; cleanup registered through public `Runtime.Scope` discharges once via `Scope.exit` before the abort settlement observation. `PinnedConn.route` also exposes `run`, which validates the calling step is the connection owner, places a `PinnedConn`-carried body on the owner lane through `Pinned.placeOn`'s strict settlement protocol, and binds the fired owner-lane context into the `PinnedConn` handed to the body; direct callers and non-pinned machines keep the ownerless `LeanIn.Async.awaitOp` context and the base lowering. `tests/machine-await-contract.md` states and pins the route and delivery rows (MA1–MA11): run one with `nix develop -c bash tests/machine-await-contract.sh MA1` (substitute MA2–MA11) after `nix develop -c lake build controls`; MA1–MA2 pin the route and its foreign-step refusal, MA3–MA7 the op-route await, spawn-join and spawn-await owner-lane delivery rows, and MA8–MA11 refused delivery, focused stop and scope-cancellation outcomes.

For the stock backend, a body writes `await (LeanIn.Async.Machine.awaitOp () pending)` with `pending : Std.Async.Async α`. Its `Awaitable Unit (Std.Async.Async α) (Except IO.Error α)` instance sends `Except IO.Error α` to the continuation. `LeanIn.Async.StdAsync.drive ops entry` returns `Std.Async.Async` for the machine's result; it does not start or poll a stock loop, so the caller runs the returned computation (for example, with `Std.Async.Async.block`).

**Direct-import compatibility.** `LeanIn.Async.Machine.awaitOp`, `Awaitable` and `MachineEntry` are declared in `LeanIn/Async/Machine.lean`; `LeanIn.Async.StdAsync` publicly imports that neutral API and provides the `Std.Async` instance and driver. This path does not import LeanIn runtime modules. `LeanIn.Async` still declares the compiler and the existing `LeanIn.Async.awaitOp` adapter over `LeanIn.Task.Async`, and retains its LeanIn runtime imports. `LeanIn.Async.Op` defines the operation interface and imports only `Std`; it does not declare that adapter. A module using the old spelling must import `LeanIn.Async` instead of `LeanIn.Async.Op`; a driver-only consumer can import `LeanIn.Async.StdAsync`, while an `async def` declaration still imports the compiler module `LeanIn.Async`. This adds a backend, not a compiler split.

**Generated machine surface.** A compiled machine's generated `run`, the internal `runWithAbort`, `spawnWithAbort`, `spawnAwaitWithAbort`, `spawn`, `spawnAwait` and `step` names and its state type name (`name.St`) carry the authored declaration's visibility: an explicit `private` keeps the whole family unexported even inside a `public section`, an explicit `public` exports it, and an unmodified declaration follows the ambient module/`public section` visibility. Its constructors and fields are internal, including the `__asyncDone : CompletionOf ε R` and `__asyncAbort : LeanIn.Async.AbortDestination` fields carried in every state; `CompletionOf` keeps its public `done`/`fail` shape and the abort destination is separate; no new public observer type is added — the observation surface is the `CompletionOf` + `AbortDestination` pair passed to `runWithAbort`. The native abort source is a transport failure from a compiled `Op.read`/`Op.send`/`Op.sendAll` that invokes `__asyncAbort` directly and bypasses typed catch handlers, and compiled `spawn`/`spawnAwait` calls inherit the caller's destination through generated internal `spawnWithAbort`/`spawnAwaitWithAbort` while public `spawn`/`spawnAwait` keep their signatures and delegate with `AbortDestination.unscoped`. The acceptance case's cleanup registers through the existing public opaque `Runtime.Scope` API (`Runtime.Scope.onExit` before awaiting the child, `Scope.exit` before recording settlement), not a compiled bracket/finalizer syntax; compiled bracket/finalizer integration and cleanup-failure policy remain planned. An inlined unexported single-use completion callback adds states merged into the caller's `St`/`step` and no separate family; a kept callback adds `<parent>.<name>.St`, `<parent>.<name>.step` and `<parent>.<name>.run` with the enclosing declaration's visibility, its state 0 carries the captured authored parameters in authored order and direct continuations `R → IO Unit` and `ε → IO Unit` (no `CompletionOf` field or value); its constructors and fields are internal layout. The compiler options `reportInlining`, `computedInlining`, `mergeBound` and `pruneDeadCaptures` are diagnostic and policy options, not generated declarations or effect verbs; the awaitability table is unchanged. Nothing promises that layout across cuts, and a surface that is removed takes its generated names with it: the `LeanIn.Http.Server.drive` and `driveStream` machines, whose generated names this paragraph once pinned for LeanIO, went with the HTTP layer in 0.11.0.

The compiled body's neutral `awaitOp` invokes the selected `Awaitable` instance with its route and the generated `resume`/`fail` callbacks; it captures no firing carrier or executor. This is the context and lowering for a direct caller or a non-pinned compiled machine. Under the LeanIn instance, the existing `LeanIn.Async.awaitOp` starts a `Task.Async` under `push : LeanIn.Task.Item → BaseIO Unit`; an asynchronous completion is delivered through that inject, while a synchronous completion resumes in-step. In a service `LocalHandler` body, `LeanIn.Async.Service.Local.onOwner` keeps that LeanIn continuation on the entry's carrier without changing the wrapped operation's registration or wake path. The `Std.Async` instance uses route `Unit`; it resumes a `.pure` computation inline and chains an `.ofTask` continuation to the task. The driver returns `Std.Async.Async` and the caller runs it; the driver does not poll the stock loop. A `PinnedConn`-carried compiled machine instead lowers its op-route awaits to `PinnedConnRoute.awaitOp`: its operation context carries the source push as `resume`/`routeAt`/`resumeShared`, empty ambient `Local`, the connection's recorded owner-wake route, and — when launched through `PinnedConn.route.run` — the bound owner identity state and stop capability, while the classifier and `Awaitable` shapes are unchanged (MA1, MA3–MA4, MA8–MA11).

The decision, recorded before the implementation:

- **Chosen: one fixed public machine form**, `LeanIn.Async.Machine.awaitOp`, classified syntactically like the other effects. `Awaitable` supplies the route and computation behavior: LeanIn retains its inject-backed `Task.Async` adapter, while the stock backend uses `Unit` for `Std.Async.Async`. The body still has no firing `Ctx`; the selected instance provides the route without a global executor.
- **Rejected: a public effect-classifier registry.** An attribute mapping a syntax pattern to a resume shape would expose the compiler's private effect descriptors and their lowering, and would make an external package's macro-time registration order part of the public contract.
- **Rejected: accepting any `*.run`-shaped term.** The existing machine-call rule is provenance-checked (`machineAttr`/`spawnAttr`); widening it by shape would let a hand-written function that merely ends in `run` suspend the machine with no completion contract. An external package's compiled machines are already accepted, because the tag is written by the generator.
- **Rejected: an `async def` wrapper that blocks on `IO`.** That occupies the carrier for the operation's whole duration and makes cancellation unreachable, which is exactly what the NATS consumer cannot have.
- **Rejected: an implicit global or hidden executor.** The backend route stays explicit on `LeanIn.Async.Machine.awaitOp`; the Std driver uses `Unit`, while LeanIn's adapter uses its inject. Neither backend depends on a hidden executor.

Cancellation is not added by the neutral await form. For LeanIn transport operations, callers resolve the operation's own stop handle; `awaitOp` does not cancel a computation that ignores it. Cancelling an enclosing request remains the `LeanIn.Async.Service` shell's job: it settles the entry and resolves the stop handle given to the handler. In a pinned-body machine, the pinned await helper still registers a closed settlement item under the connection owner-stop capability before starting, so a stop or refused delivery settles the awaiting body once on the owner lane through its abort destination with cleanup via `Scope.exit` before settlement and ignores a late completion (MA8, MA10, MA11), without setting the awaited operation's own token; scope cancellation delivering a typed outcome keeps the resumed handler and cleanup on the owner lane before settlement (MA9).

A resolved `Join` cell settles its continuation immediately on the registering step — an already-resolved cell's continuation runs now rather than parking ([Io:683-695](../LeanIn/Runtime/Io.lean#L683-L695), [Task/Basic:1500-1504](../LeanIn/Task/Basic.lean#L1500-L1504)). The delivered item carries the waiter's token while the route it reads is the firer's — the sync-retry stamping turns on that split — and for raw-operation and unpinned process-wait waits the registering step's own shared route is used ([Task/Basic:1328-1332](../LeanIn/Task/Basic.lean#L1328-L1332), [Io:636-638](../LeanIn/Runtime/Io.lean#L636-L638), [Io:656-660](../LeanIn/Runtime/Io.lean#L656-L660)). The cell's value is one-shot: `JoinValueCell` is empty until the resolution that fills it and the value never changes afterwards, and `Join.resolve` publishes through the release compare-exchange before delivering its waiters ([Task/Basic:1346-1353](../LeanIn/Task/Basic.lean#L1346-L1353), [Task/Basic:1455-1465](../LeanIn/Task/Basic.lean#L1455-L1465)). For the race side — first-wins settlement and how a loser settles — see [06 — I/O and timers](design/06-io-and-timers.md#withtimeout-races-a-computation-against-a-clock).

First-wins publication means a losing writer touches neither the value nor the waiter list ([Task/Basic:1491-1511](../LeanIn/Task/Basic.lean#L1491-L1511)), and a race winner's claim discards a mid-completion loser's result; a `select` loser whose handle you kept is still awaitable ([Task/Basic:1881-1910](../LeanIn/Task/Basic.lean#L1881-L1910)). On the pinned route an arm with side effects resolves its own `Join` cell from a `Pinned.handle` completion observer (`race2ReadArm`) so the late outcome stays readable. The full statement — first-settler cells, race loser classes and the mailbox wake-cell contracts — is in [06 — I/O and timers](design/06-io-and-timers.md#delivery-and-settlement-invariants).

### Authoring machines from another package

`examples/handler-package` is a separate Lake package that requires `leanin` by path and declares its machines with the same `async def` form an in-tree module uses. It defines:

- `echoHandler`, which awaits a harness-clock timer and then a `Task.Async (Except IO.Error ByteArray)` it owns, through `LeanIn.Async.awaitOp`, and returns the payload concatenated with the operation's answer;
- `outerHandler`, which awaits `echoHandler.run` — the generated runner of a machine declared in another module;
- `spawnOuter`, which takes `echoHandler.spawn`'s `RawCell` and joins it;
- `failingHandler` and `outerFailing`, whose uncaught `throw` arrives as `.error` on the entry's `EAsync` and on the awaiting machine's failure channel;
- `serviceEcho`, a handler adapted with `LeanIn.Async.Service.Handler.machine` and accepted, published and drained through the service shell.

The generated names carry the authored declaration's visibility (an explicit `private`/`public`, or the ambient module/`public section` default when unmodified): `name.run` (the public runner taking a `LeanIn.Async.CompletionOf ε` last and seeding `AbortDestination.unscoped`; `Completion` is the `IO.Error` abbrev), the internal `name.runWithAbort` (the runner a direct machine-call await resolves to, taking the same completion plus the caller's `AbortDestination`), the internal `name.spawnWithAbort` and `name.spawnAwaitWithAbort` (the runners a compiled `spawn`/`spawnAwait` call resolves to, taking the public spawn/spawnAwait arguments plus the caller's `AbortDestination` and starting the child through `runWithAbort`), `name.spawn` (the public push-taking spawner returning a `RawCell`, delegating with `AbortDestination.unscoped` for direct callers), `name.spawnAwait` (the public spawn-awaiter that starts the child through the inject and resumes the caller with the child's result, delegating with `AbortDestination.unscoped` for direct callers), and the state type name `name.St`. The constructors and fields of that state type are internal and may change between cuts; the hand-written code depends only on the runner, the spawner, the spawn-awaiter, and the result type. A path that never reaches `return`, `throw`, or another terminal never resolves its completion.

Run the check — it builds the external package from its own directory, then drives every machine, and one service, on a `HarnessClock`; no live clock, no network:

```bash
nix develop -c bash tests/handler-package.sh
```

### A service shell over the closeable channel

`LeanIn.Async.Service` (`LeanIn/Async/Service.lean`) is the shell between an accept loop and handlers. `Service.new` takes a handler, a publication (`Res → Task.EAsync ε Unit`), a fault sink, the executor's inject and the dispatch capacity. `accept` mints `Accepted (Request Req)` — the constructor is private, so a handler receives only a payload the shell accepted, together with the entry's stop handle — counts one outstanding unit in a `Task.Sync.WaitGroup`, hands the request to a `Task.Sync.Channel`, and starts one dispatcher (idempotently; `start` is public for a caller that wants the dispatcher's handle). The dispatcher spawns one handler computation per accepted request until the channel is closed and drained. Each of those spawns is routed through the receiving step's local route, so the new handler takes the dispatcher's LIFO slot. A later spawn may displace a slot occupant into that worker's ring, where a thief may steal it. If a slot remains occupied when its LIFO allowance expires, the executor flushes it to the shared inject, where another carrier's ordinary take may consume it. Initial entry placement is best effort, with no round-robin, no fairness, no N-on-N distribution (one entry per carrier) and no per-subscription order. The handoff does not park: a full dispatch queue reports `AcceptResult.full` and a draining service `AcceptResult.closed`, and both roll the unit back, so capacity is the caller's backpressure and no counted request is left unhanded.

A handler result starts the publication computation as an `awaitOp`, and the unit is done only after that computation completes; a handler failure reaches the fault sink and done-counts without publishing an answer; a publication failure reaches the same sink and still done-counts. `drain` closes the accepted channel and waits on the outstanding units, so a request queued before the close is still handled; each entry is waited for until it settles, and a successful cancellation settles it at once.

`Service.drainWith` takes a `LeanIn.Runtime.Drain.Policy` (`Policy.settle`, `Policy.cancelAfter clock after`, `Policy.abort`) and returns a counted `LeanIn.Runtime.Drain.Report`: it stops admission at the service's drain gate, closes the accepted channel so already-queued handoffs still run, and waits for every accepted entry's drain ticket to settle. `.cancelAfter` arms the supplied clock (never a live clock unless the caller supplied one) and retires the timer when all entries settle before the deadline; a deadline win or `.abort` requests cancellation of each still-running entry through `Entry.cancel`, which resolves its stop handle and settles the entry, while an entry already publishing refuses cancellation and keeps `drainWith` waiting until its publication completes. New `accept` calls after admission stops return `.closed` without counting or handing off. `LocalService.drainWith` delegates to the same lifecycle; `drain` keeps its `Task.Async Unit` result.

`Handler.machine` adapts a compiled machine's generated `run` (the shell supplies the inject and the completion). `Handler.io` is the compatibility bridge: the action runs inside the entry's first step, blocking the carrier that fires it until it returns — on the dispatcher's carrier no further handoff is taken until then, so admission backs up behind the dispatch capacity, and a carrier that runs a stolen, displaced entry blocks on it too. It is not interrupted by cancellation: a successful `Entry.cancel` settles the entry's unit immediately, so drain may return while the synchronous action still runs.

`Handler.machineLocal` instead builds a `LocalHandler` whose body receives the entry's `Local` capability; awaiting through `LeanIn.Async.awaitOp push (Local.onOwner l op)` resumes the generated post-await continuation on the carrier that fired the handler's first step, even when the pending computation is completed from another carrier. That capability records the carrier that actually fired the entry rather than one chosen for it, so it is continuation affinity and not an initial placement guarantee. `Service.newLocal` builds that handler into a separate `LocalService` (`accept`, `start`, `drain`, `outstanding`, `cancel`), which runs every entry on that route. Only that route is affine: `Handler.machine` and `Service.new` stay on the shared-inject route, where a continuation resumes on whichever carrier completes its pending computation, and a `LocalHandler` is not a `Handler`. `tests/service-affinity-contract.md` states the same-run SA1 check, with the ordinary service and a deliberate foreign delivery as controls.

`Entry.cancel` succeeds while the handler is running: it settles the unit immediately (so drain no longer waits for it), marks the entry cancelled, and resolves the stop handle, which is what a stop-aware operation returns on. A cancelled handler's later completion is dropped and publishes nothing; an entry whose answer is already being published returns `false` from `cancel`, because bytes already sent stand, and under `Service.drainWith` that refusal keeps the entry counted and the close waiting until the publication settles.

The six acceptance behaviours, and the capacity refusal, run on a `HarnessClock` with scripted handles; `tests/handler-service-contract.md` states each scenario:

```bash
nix develop -c bash tests/handler-service-contract.sh HS1   # also HS2–HS7, or no argument for all
```

### A long-lived parked-lane loop on one captured lane

A loop that must stay parked across many wake cycles can use `LeanIn.Runtime.ParkedLane` instead of spawning a computation per item. The owner creates one bounded home with `Home.new capacity` (capacity zero is refused), offers items with `Home.tryOffer` (never parks; `.offered`/`.full`/`.closed`) or `Home.offer` (parks while full; `.offered`/`.closed`), attaches one supplied step with `attach` or `Pinned.attachLane`, and observes the typed exit through `Lane.awaitExit`. The home, ticket and lane are opaque; the step returns `Step.continue value` for each item or `Step.exit value result` to end, and each item's `β` value returns through its own `Ticket.await`, stable on repeat await and never cancelling the item or lane. `Home.close` stops admission and drains accepted items to `.closed`; `Home.cancel reason` claims cancellation first-wins, resolves the stop handle the step received, and settles unprocessed tickets once before `.cancelled reason`; an uncaught step error settles its ticket and exits `.failed cause`. The full operation set, its awaitability rows, and the Pinned-context versus Task/IO-carrier boundary are in [the interface page](interface.md#parked-lane-attach-on-one-captured-lane).

**From a Task/IO owner loop.** `ParkedLane.attach h step` is a `Task.EAsync` operation and needs no `Pinned` token. It captures the calling step's recorded owner lane — its opaque firing identity, matching owner-stop capability and registered-lane check, and owner-wake route, never the writable worker fields — so it must be called from a step on a runtime lane; an unbound, forged or foreign step is refused with a typed `userError` naming `ParkedLane.attach`. This is the shape for a hand-written loop, a `LocalService` handler, or a compiled body awaiting the machine-op route over a `PinnedClient`-class handle: the loop's steps run on the captured lane, so `PinnedClient`'s one-read-at-a-time `.busy` admission and captured-route owner refusals apply exactly as they do outside the loop. Steps run one at a time; an off-lane sub-completion may resume the step wherever the awaited operation delivers it, and the loop commits its continuation back to the captured lane with a wake before the next step. A compiled `PinnedConn`-carried pinned body instead lowers its op-route awaits, spawn joins and spawn-awaits through `PinnedConn.route`'s helpers, which register a closed settlement item and commit the resumed caller's continuation to the connection owner lane while internal delivery and child callbacks may run off-lane (MA3–MA11).

**From a `Pinned` body.** `Pinned.attachLane h step` is the same primitive spelled in `Pinned`: it captures the same lane identity from the pinned environment, requires the firing lane to be the connection owner (a foreign lane is refused through the pinned error channel), and returns `Pinned (Lane δ)`. Every commit on this route uses the foreign-safe pinned commit with wake, so an awaited sub-completion resolved on another worker still returns the loop continuation to the captured lane before the next step runs. No `Task.EAsync`→`Pinned` lift or new monad is added.

The public scenarios PK1–PK4 in [`tests/parked-lane-contract.md`](../tests/parked-lane-contract.md) state the contract and the commands that run it: PK1 repeated park/execute/return/re-arm and typed exit, PK2 one-read-at-a-time and captured-route owner checks through the attach loop with `Pinned.attachLane` and an off-lane return, PK3 close drain and cancellation with exactly-once ticket settlement, and PK4 step-failure ticket settlement and `.failed cause`. The primitive adds no timer arm, no handler-cancellation combinator and no drain combinator of its own; the generic `LeanIn.Runtime.Drain` combinator and handler cancellation compose with it through `Drain.admit` gating offers, `Home.close`/`Home.cancel`, `Ticket.await` settling each drain ticket once, and `Lane.awaitExit`. The pinned and shared group serve routes also compose `LeanIn.Runtime.Drain` under `Policy.settle`, with the counted closure and report described below. It offers no cross-executor or arbitrary-worker placement and no timing, fairness or ordering promise beyond the existing channel and executor rules. `Pinned.attachLane`'s foreign-firing-lane refusal is checked by focused source review and typecheck rather than a public scenario, because no public pinned entry can fire a pinned body off its connection owner lane.

### Draining an episode with the drain combinator

`LeanIn.Runtime.Drain` (`LeanIn/Runtime/Scope.lean`) is the generic episode-drain combinator over opaque `Drain` and `Drain.Ticket` values. `Drain.new : IO Drain` starts an open episode. `Drain.admit (d : Drain) (onCancel : IO Unit) : IO Admission` atomically either accepts an item, incrementing the accepted count, registering its one cancel action and returning `.accepted ticket`, or returns `.refused` when admission has stopped or closed, counting nothing and registering no action. Admission and its count are atomic with respect to `Drain.stopAccepting` and `Drain.close`, so an accepted ticket is always counted. `Drain.stopAccepting d` is idempotent, refuses later admits and leaves accepted items untouched. `Drain.Ticket.settle t : IO Bool` is first-wins and exactly-once under the episode lock: the first call counts the settlement and returns `true`, and every later call returns `false` and changes nothing.

`Drain.close (d : Drain) (policy : Policy) : Task.Async Report` is the single terminal operation and is first-wins and idempotent: the first call stops admission, claims the policy and runs the close; every later call awaits and returns the same report. `Policy.settle` waits until every accepted ticket settles and reports `CloseKind.closed`. `Policy.cancelAfter clock after` waits only on the supplied `Clock`'s deadline: completion before the deadline retires the timer and reports `.closed` with no cancel requests; a deadline win requests cancellation once for each still-unsettled ticket, waits for every settlement and reports `.timedOut`. `Policy.abort` requests cancellation once for each still-unsettled ticket immediately, waits for every settlement and reports `.aborted`. `Report` carries `kind`, `accepted`, `settled`, `cancelRequested` and `cancelFailures`, and every returned report has `settled == accepted`; the report is published only after every requested cancel action has returned. Cancel actions are claimed under the episode lock once per unsettled ticket and run outside the lock, so an action may settle its own ticket; a ticket that settled before the trigger is not cancelled, and a cancel action that throws `IO.Error` is caught and counted in `cancelFailures` without settling its ticket or aborting the close, so an uncancellable item keeps the close waiting until its own settlement path calls `Drain.Ticket.settle`.

**With Service handlers.** `Service.drainWith` and `LocalService.drainWith` close the service with a policy and return the counted `Drain.Report`; under timeout or abort the registered cancel action is `Entry.cancel`, so a stop-aware running handler resolves its stop handle and settles its ticket, while an entry already publishing refuses cancellation and keeps the close waiting until publication completes.

**With ParkedLane.** Gate each offer with `Drain.admit`, register `Home.cancel h reason` as the ticket's cancel action, and have each accepted item's waiter await `ParkedLane.Ticket.await` and call `Drain.Ticket.settle` once from that outcome. Normal close-drain uses `Drain.stopAccepting` and `Home.close h`, then `Drain.close d .settle` for `.closed` and `Lane.awaitExit` for `.closed`. Timeout or abort invokes the registered `Home.cancel`, settles each drain ticket once from the parked ticket's outcome, reports `.timedOut` or `.aborted`, and observes `.cancelled reason` from `Lane.awaitExit`. `Drain` owns no `ParkedLane` state; the caller owns the waiter that maps each parked ticket to its drain ticket. **With the group serve routes.** `Runtime.serveGroupCarriers` and `Runtime.serveGroupCarriersShared` close through `Drain` with `Policy.settle`: each listener closes after its accept loop stops, every paired body handle is awaited to its actual terminal after connection close and counted cleanup and its ticket settles once, a connection refused by the finite count or a stopped admission is closed with no body, and `Runtime.serveGroupCarriersWithReport`/`Runtime.serveGroupCarriersSharedWithReport` return the episode's counted `Drain.Report` beside the existing pair ([tests/drain-contract.md](../tests/drain-contract.md)).

**Limits.** Timeout uses only the supplied `Clock`, never `Clock.live` unless the caller passed it. Every policy waits until every accepted ticket settles and every requested cancel action has returned, so an item that never calls `Drain.Ticket.settle` or a cancel action that never returns blocks the close; cancel-action failures are counted rather than replacing that wait. Handler cancellation stays cooperative: `Entry.cancel` settles a running entry and resolves its stop handle, while a handler that ignores the stop handle may keep running after its ticket settled and publishes nothing late. The group serve routes use only `Policy.settle` (they offer no `cancelAfter` or `abort` group policy): their closure waits for every accepted body's actual terminal including counted cleanup, so a body that never reaches terminal blocks the route return, and a refused connection is closed without a body and counts nothing in the report.

## Names and ascriptions

Every name the body binds is a field of the next state. A field carries a type in one of three ways:

1. the value's type is known from the effect (the table above);
1. the binding is ascribed — `let n : Nat := await (…)` — and the ascription is **checked on the binder**, so a mismatch fails at elaboration whether the value is used later or not;
1. the type cannot be inferred, in which case compilation fails with `async: cannot determine the type of state field …` rather than guessing `Unit`.

Values that live across a suspension need (1) or (2). A `let` that is dead before the next suspension is dropped, but its ascription is still elaborated against the bound value.

## Running what you compiled

```lean
let l ← LeanIn.Runtime.Listener.bind (LeanIn.Runtime.loopback 8085)
let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
let push := LeanIn.Runtime.sharedPush e
```

A result-bearing call needs no push of its own: `name args` is a `Task.EAsync ε T`, and `LeanIn.Runtime.run e (name args)` drives it to `Except ε T` (`IO.Error` by default). `push` is the executor's inject for `spawn`, `acceptRaw`, and the internal runner when a long-lived machine is started without awaiting a terminal.

## A complete server, worked through

The program this section was written around, `LeanIn/Exe/Hello.lean`, was removed in 0.11.0 with the rest of the HTTP layer: it was a bind/serve/handler server, and its handler answered an HTTP request. What remains in the tree is the same composition without a protocol — `LeanIn/Exe/DefuncEcho.lean`, whose hand-written accept loop over `Runtime.Listener.accept` runs a compiled machine on each accepted connection (its `cps` mode spawns the comparison instead). The machines below are `hello`'s as they were, kept because they are the shapes a server actually uses: a read with a deadline, a spawn-and-select race, a timer, keep-alive recursion, and a close whose refusal is reported.

The runnable witness is `SC27`, which drives the compiled raw-TCP echo machine `defuncEcho async` over two sequential loopback connections and compares the echoed bytes:

```bash
nix develop -c bash tests/executor-contract.sh SC27
```

### A request with a deadline

`readRequest` races the read against a stated instant. The result distinguishes a stalled read (`none`), an end of stream (`some (.ok none)`), bytes, and a transport failure. The failure is **closed before it is raised**, so the connection has one cleanup owner:

```lean
async def readRequest (c : LeanIn.Runtime.Conn) (clock : LeanIn.Runtime.Clock) :
    Option ByteArray := do
  let rt := await (LeanIn.Runtime.Io.recvTimeoutRaw c clock.schedule 5000 65536)
  match rt with
  | none => return none
  | some (.ok none) => return none
  | some (.ok (some bs)) => return some bs
  | some (.error e) =>
      let closed := await (LeanIn.Runtime.Io.closeRaw c)
      if closed then throw e else throw (IO.userError s!"{e}; and the loop refused the close")
```

The deadline is a clock effect, not a stock sleep: a harness clock advances it and a live clock arms a wheel entry. `clock.schedule` is the same function the read uses, so a test can move the deadline without changing the machine.

### Spawn, select, and a timer

The body comes from two child machines at different delays; the parent selects the first completion. This is `spawn` plus `selectRaw`, with a timer as the thing that makes the race meaningful:

```lean
async def helloAfter (c : LeanIn.Runtime.Conn) (clock : LeanIn.Runtime.Clock)
    (d : Std.Time.Millisecond.Offset) (payload : ByteArray) : ByteArray := do
  await (LeanIn.Runtime.Io.sleepRaw clock.schedule d)
  return payload

async def helloBody (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : ByteArray := do
  let hFast : LeanIn.Runtime.RawCell (Except IO.Error ByteArray) :=
    await (helloAfter.spawn push c clock 1 "hello".toUTF8)
  let hSlow : LeanIn.Runtime.RawCell (Except IO.Error ByteArray) :=
    await (helloAfter.spawn push c clock 25 "slow".toUTF8)
  let winner : Nat × Except IO.Error ByteArray := await (LeanIn.Runtime.VM.selectRaw hFast hSlow)
  match winner.2 with
  | .ok body => return body
  | .error e => throw e
```

Two details matter. `spawn` returns a `RawCell`; `selectRaw` waits on two cells of the same type and returns the winning index and value. The loser is **not cancelled**: its timer still fires and its cell resolves, but no one awaits it. That is the intended shape for a race with no side effects. When a loser's outcome matters, await the kept spawn handle: `RawCell.await` reads the late completion, running now if the cell already holds it and parking otherwise ([VM:120-135](../LeanIn/Runtime/VM.lean#L120-L135)). A `RawCell` exposes only `new`, `resolve` and `await` with no user observer hook ([VM:91-95](../LeanIn/Runtime/VM.lean#L91-L95)), so the completion-observer stash — an arm resolving its own `Task.Join` cell from an observer — is the pinned route's pattern (`Pinned.handle`, as in `race2ReadArm`), documented in [06 — I/O and timers](design/06-io-and-timers.md#delivery-and-settlement-invariants). `helloConn` then joins the body-building machine with `await (helloBody.run c push clock)`, writes the response, and closes.

The two new forms compose the same machines differently. `spawnAwait` starts one child through the executor's inject and resumes the parent with that child's result — no handle, no cell; the await order is the composition:

```lean
async def helloJoined (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : ByteArray := do
  let first : ByteArray := await (helloAfter.spawnAwait push c clock 1 "hello".toUTF8)
  let second : ByteArray := await (helloAfter.spawnAwait push c clock 25 "slow".toUTF8)
  return first ++ second
```

Both children start through the inject, but the parent resumes only when the child it awaited completes, so `helloJoined` answers in await order, not completion order — a fan-out that races the two children against each other is the `selectRaw` shape above. A deadline-race form bounds one machine call with `timeoutRaw`:

```lean
async def helloBounded (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Option ByteArray := do
  let raced : Option (Except IO.Error ByteArray) := await (LeanIn.Runtime.timeoutRaw push clock 5 (helloAfter.run c clock 20 "slow".toUTF8))
  match raced with
  | none => return none
  | some (.ok body) => return some body
  | some (.error e) => throw e
```

The bound value is typed `Option α` with `α` the body's mapping — `Option (Except IO.Error ByteArray)` for a result-machine call. A deadline win reads `none` at the deadline and does not interrupt the loser: the child's 20 ms sleep still runs to its own completion, which the race's first-wins claim discards, and nothing is withdrawn; a body win reads `some v` and retires the timer's wheel entry eagerly, so the fire is inert. The first-class timer itself is `LeanIn.Runtime.timerRaw`, which resolves a cell at a deadline and joins `selectRaw` or a shared first-wins cell as a direct race arm — no wrapper machine needed for the timer arm. The compiled witnesses for these forms are SC28 (spawn-await over a real socket), SC30 (the timer as a race arm, both ways) and SC31 (the bounded machine call and the loser protocol):

```bash
nix develop -c bash tests/executor-contract.sh SC28   # also SC30, SC31 — the spawn-await, timer and timeout witnesses
```

`LeanIn.Runtime.select` is the native heterogeneous select for the task layer, distinct from `selectRaw`, `timerRaw`, `timeoutRaw` and the `select!` macro ([VM:250–261](../LeanIn/Runtime/VM.lean#L250-L261)). Its arms are a non-empty list of `SelectArm ρ` descriptors mapped into one common result type: `SelectArm.cell (cell : Task.Join α) (onValue : α → ρ)` over a completion cell, and `SelectArm.timer (clock : Clock) (delay : Std.Time.Millisecond.Offset) (onFire : ρ)` as a one-shot timer arm. It spawns no child task per arm and returns the winning arm's mapped value directly (no index). Among cell arms already resolved at the call list order wins; while waiting, the first completion to take one shared first-wins claim wins, and a timer arm becomes ready only when its executor-delivered fire runs as the clock advances. On selection every losing cell waiter registration and every losing timer wheel entry is withdrawn synchronously before the winning continuation runs, so repeated loops do not accumulate waiters or idle timers; the select withdraws only its own registrations and never cancels a cell's producer, and a losing cell's later value remains available through `Join.value?` and other awaiters. Cancelling the selecting task withdraws all its cell waiters and timer arms and runs no continuation. `LeanIn.Task.Join.waiterCount` is the read-only diagnostic reporting the waiter entries currently registered on a cell ([Task/Basic:1848](../LeanIn/Task/Basic.lean#L1848)). The new task-layer operation changes none of the existing surfaces: `selectRaw` remains over two same-typed `RawCell`s and leaves the loser's waiter registration in place; `timerRaw` still resolves a cell at a deadline and returns its retirement action; `timeoutRaw` remains the first-wins deadline race over a Tier-1 suspension; and homogeneous `Task.select`/`select!` still cancel nothing and leave losers awaitable. `Runtime.select` is not a classifier-recognized form and the names in `LeanIn/Async.lean` are unchanged; a compiled body awaits it through `awaitOp`, and monadic code through `Task.Async.await` ([tests/select-contract.md](../tests/select-contract.md) SL1–SL5, [tests/persistent-read-probe.md](../tests/persistent-read-probe.md) PR1–PR2). The persistent-read probe measures `Join.value?` live payloads and `Join.waiterCount` retained waiters at quiescent checkpoints before one persistent read resolves and across 64 losing cycles, with affirmative pre-resolution controls (`controlWaiters = 1`, `controlLivePayloads = 0`), clearing the replacement selection API against the bounded-waiter rule before the old path is removed.

For a `ParkedLane` loop, the step is an arbitrary `Task.EAsync IO.Error (Step β δ)` running on the captured lane, so it can compose a three-arm `Runtime.select` over a read cell, a wake cell and a timer arm to reap idle waiters and timers on every cycle:

```lean
let outcome ← Task.EAsync.ofAsync
  (LeanIn.Runtime.select
    (LeanIn.Runtime.SelectArm.cell readCell (fun r => ReadOutcome.read r))
    [ LeanIn.Runtime.SelectArm.cell wakeCell (fun w => ReadOutcome.wake w),
      LeanIn.Runtime.SelectArm.timer clock idleDelay ReadOutcome.idle ])
match outcome with
| .read r => return .continue (handle r)
| .wake w => return .continue (handleWake w)
| .idle => return .continue rearm
```

`ParkedLane` itself still adds no select or timer arm; the composition lives inside the step. The select promises no fairness or ordering beyond the stated list-order tie among already-ready cell arms and the shared first-claim rule.

### Keep-alive is just recursion

`helloKeep` reads, answers, and `recurse`s with the connection carried forward. No loop variable and no call-stack growth: the compiler re-enters the same state with the current fields.

```lean
async def helloKeep (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Unit := do
  let req : Option ByteArray := await (readRequest.run c clock)
  match req with
  | none =>
      let closed := await (LeanIn.Runtime.Io.closeRaw c)
      if closed then return () else throw (IO.userError "helloKeep: the loop refused the close")
  | some _ =>
      let body := await (helloBody.run c push clock)
      await (LeanIn.Runtime.Io.sendAllRaw c #[response body false])
      recurse
```

The accept loop chooses between this and the close-after-one machine; both are spawned per connection with `helloKeep.spawn`/`helloConn.spawn`, and the handle is deliberately discarded so one connection's failure stays at that connection.

### Which primitive for which job

| job                               | primitive in this page                      |
| --------------------------------- | ------------------------------------------- |
| fan out and join a specific child | `Foo.spawn push c …` then `RawCell.await h` |
| start one child and await it      | `Foo.spawnAwait push c …`                   |
| take the first of two completions | `VM.selectRaw h0 h1`                        |
| take the first of heterogeneous arms | `LeanIn.Runtime.select arm arms` |
| bound a read                      | `Io.recvTimeoutRaw c clock.schedule d size` |
| bound a machine-form suspension   | `timeoutRaw push clock d body`              |
| wait a stated interval            | `Io.sleepRaw clock.schedule d`              |
| keep a connection alive           | `recurse` with the connection carried       |
| run a background child            | `Foo.spawn` and discard the handle          |
| close and report a refusal        | `Io.closeRaw c`, then `throw` if `false`    |
| answer a request                  | `Io.sendAllRaw c #[head, body]`             |

Join and select are both ordinary awaits: `RawCell.await h` parks on one handle, while `selectRaw` parks on two and returns the winner's index and value. A discarded spawn handle is a background task; there is no supervision unless the loop awaits it. The new rows spell out fully in the effect-set table: `Foo.spawnAwait push c …` starts one child through the inject and resumes with its result, and `LeanIn.Runtime.timeoutRaw push clock d body` bounds a Tier-1 suspension against a deadline. `LeanIn.Runtime.select` is the task-layer heterogeneous cell/timer select awaited through `awaitOp`; it is not a classifier effect and is distinct from `selectRaw`.

### What the example does not do

It does not supervise the spawned connection handles, and it has no graceful-stop path: the accept loop ends only when `acceptRaw` can no longer complete. The runtime's own serving entries add the rest — `Runtime.Net.serveUntilStoppedWithDeadline` gives a drain a deadline, `VM.requestScope` gives a connection a request scope, and `Runtime.Net.runCarriersWait` starts carriers — so the compiled example stays small enough to read.

## Cleanup ownership

A connection failure has exactly one cleanup owner, so no failure closes a connection twice and none leaves it open:

- an **asynchronous completion failure** (a read or write that the loop reports as failed) is closed by the loop, which raises if the shim refuses that close;
- an **immediate submission refusal** (the shim rejects the read or write itself, so no completion will ever arrive) is closed by the primitive that made the submission, which raises if the close is refused too;
- an **end of stream** is closed by the machine, which raises if the close is refused.

A send returns its `Except IO.Error Unit` whether or not the body binds it: an unbound send discards the value and continues, so binding changes what the body can inspect, not whether the path ends. The cleanup owners above are unchanged; a failed send leaves the connection closed by the loop, and the next operation on it fails at that operation.

## What fails loudly

- An `await` on an unserialized form: `async: unsupported effect`.
- A machine call whose name is not a compiled machine's tagged `run`, or whose arity is wrong.
- A machine-call await whose callee has a different raise type: `async: machine-call await … crosses raise types …` — cross families through the value channel (`Task.EAsync` / `attempt`).
- A spawn whose target is not the generated spawner of a tagged run.
- A callback declaration nested inside control flow or another callback: `async: callback declarations are top-level items of the enclosing `async def` …`; a duplicate callback name: `async: duplicate callback …`; an invocation of an undeclared callback: `async: unknown callback …`; a callback invocation with arguments: `async: callback invocation … takes no arguments — await `(callback <name>)` only …`; a callback capturing an enclosing local binding: `async: callback … captures enclosing local …`; a callback body awaiting a machine of another raise family: `async: callback … awaits machine … with a different raise type …`; a callback invocation cycle: `async: callback invocation forms a cycle …`. A `throw` of another type inside a callback is a Lean type mismatch against `__asyncFail : ε → IO Unit`.
- A `try` inside a `close` tail: ``async: only pure statements or a completion may follow `closeRaw` ``.
- A `let` pattern: `async: destructuring let is not supported` — bind a name and project.
- A path that can fall off the end: `async: a path does not end in recurse, a close, or halt`.
- A field whose type cannot be determined, or whose ascription mismatches: `has type Unit but is expected to have type Nat`.

The diagnostics fixture checks these rejections as compile failures:

```bash
nix develop -c bash tests/async-diagnostics.sh
```

## Limits, stated

- The effect set is closed except for the two public extensions: a pending computation through `LeanIn.Async.awaitOp push op`, and another compiled machine through its generated `run`/`spawn`. Anything else is `async: unsupported effect`; a body needing a different dynamic effect can still await a `VM.runAsync` of the interpreted machine, at the cost of an interpreter step.
- A completion callback is a declaration surface inside `async def`, not a new public effect verb or a `LeanIn.Runtime.*`/`LeanIn.Async.*` classifier pattern; it shares the enclosing raise family, captures only the enclosing declaration's authored parameters closed over invoked callbacks and captured-parameter type dependencies, and compiles according to the computed inlining policy into the enclosing machine or a separate `<parent>.<name>.St`/`.step`/`.run` family; a declared callback body may invoke another declared callback acyclically via `await (callback <name>)`, callbacks are emitted in dependency order, and a cycle is refused. Eligible unexported single-use callbacks without `recurse` or `halt` and within the active `LeanIn.Async.mergeBound` are compiled into the enclosing state machine; exported, multi-use, unsafe-terminator and over-bound callbacks keep their separate `<parent>.<name>.St`/`.step`/`.run` families. `LeanIn.Async.mergeBound` defaults to `0` (no bound applied; positive bounds opt-in) and `LeanIn.Async.pruneDeadCaptures` defaults to `false` (threaded captures are retained in every state as a documented threaded-parameter cost; opt-in pruning drops a dead capture from states of a non-recursing family, while a recursion family retains it); `reportInlining` and `computedInlining` are compiler diagnostic and policy options, not effect verbs or attributes, and the awaitability table is unchanged. `Process.withSpawn`/`Process.withSpawnPinned` keep their CPS `reap`, and compiled bracket/finalizer integration and cleanup policy remain planned.
- The service shell's cancellation is cooperative: it settles the entry and resolves the stop handle, but a handler that never awaits or polls that handle keeps running uncounted, and drain does not wait for it once the entry has settled. `Service.drainWith` waits for every accepted drain ticket to settle, and an entry already publishing refuses cancellation and keeps the policy close waiting until its publication completes. The `IO` bridge runs its action inside the entry's first step on whichever carrier fires it — the dispatcher's local slot, a thief's ring take after displacement, or any carrier's shared-inject take — and blocks that carrier for the action's duration. Publication is the caller's effect; the shell starts it and counts it, and does not retry it.
- Machine calls take one completion record last at the source and pass the caller's abort destination after it in the lowered internal `runWithAbort` call; `selectRaw` is over two cells of one type and stays the machine-form select; homogeneous `Task.select` stays over `Task` handles; native heterogeneous cell/timer selection exists as the task-layer `LeanIn.Runtime.select`, not a classifier form, awaited through `awaitOp`. A race over a wider set — machine completions against a deadline — is the shared first-wins `RawCell` idiom, each arm resolving the one cell, with `timerRaw` as a direct timer arm (SC30).
- A spawn-await's or timeout's bound result is typed by the classifier (the machine's result `R`; `Option α` with `α` the body's mapping), but `await` is do-item syntax: a conditional whose two branches await in different orders puts each await — and everything after it in that branch — inside its own branch do-item, the SC28 caller shape; there is no conditional-expression await to factor the orders out of.
- A `timeout` body must be Tier-1: a machine call, a spawn-await, an awaited operation (`awaitOp`, including the channel recv/send forms), a `sleepRaw`, or a `RawCell.await`. The value-shaping suspend policies — `recvRaw`'s end-of-stream close, `sendRaw`/`sendAllRaw`'s failure policy, the `Op.*` interface forms — are refused with the effect named; stage the suspension's result in a `RawCell` and race it against a `LeanIn.Runtime.timerRaw` arm, or spawn a runner machine that performs the suspension under its full policy and resolves a staged cell. In a `PinnedConn`-carried pinned-body machine, a Tier-1 timeout body's `awaitOp`, `spawnAwait` and join starts use the pinned `PinnedConn.route` helpers, while the outer `RawCell.await` of the race remains the base lowering.
- A timeout's loser is not interrupted: a deadline win reads `none` and the loser settles via its own path — a mid-leaf loser's effect finishes and its result is discarded by the first-wins claim, a parked loser's eventual completion is a no-op against the already-resolved race, nothing is withdrawn. The only forceful cancellation is the timer's retirement, which removes the wheel entry exactly once whether before or after the fire. `withTimeout` itself still does not cancel a running machine — a deadline win sets the loser's token and the loser settles by its own path (SC31); explicit `Scope.cancelNow` cancellation of a VM machine is the separate mechanism documented in [05 — Cancellation](design/05-cancellation.md#cancellation-across-suspensions) and the [interface page](interface.md).
- A declaration's entry `name` is an `EAsync` value; compiled code resolves a direct machine-call await to the callee's generated internal `name.runWithAbort`, which the classifier fills with the caller's completion record (`CompletionOf ε`) and the caller state's `__asyncAbort`. The public `name.run` takes only a `CompletionOf ε` and seeds `AbortDestination.unscoped`; compiled `spawn` and `spawnAwait` calls target the generated internal `spawnWithAbort`/`spawnAwaitWithAbort` with the caller's `__asyncAbort`, while public `spawn` and `spawnAwait` keep their signatures and delegate with `AbortDestination.unscoped` for direct callers. `await (name …)` on the entry value is not a classified effect. A machine-call await between different raise families is refused at compile time; cross families through the value channel (`Task.EAsync` / `attempt`).
- A result-bearing machine resolves on `return` or an uncaught `throw`. An uncaught `throw` becomes `.error` on the `EAsync` entry. A `try body catch e => handler` catches a `throw` or await fail-slot delivery inside its body extent; the handler sees `e : ε`, a throw in the handler re-raises, and nested `try`s shadow. A `throw` in a `close` tail stays terminal and an enclosing `try` does not catch it; a `try` inside the close tail is refused at elaboration. A `VMOf` machine awaited via `VM.runAsync` whose raise nobody catches throws at the await site as an `IO` exception, so a compiled `try` does not catch it — wrap the await in `attempt` to receive the failure in the value.
- The generator's fail routing covers while and for loops inside a try extent, including handler-only-live variables in the loop-head and post-loop states (VE5 pins the throwing-loop, awaiting-loop and post-loop-rest shapes). A `while` inside a try extent whose handler-only-live variable was dropped from the loop state formerly failed elaboration with `Unknown identifier`; the routed-aware liveness fix and the four contrast shapes are pinned in VE5. Shapes outside the supported grammar fail as elaboration errors, never silently: a `try` in a close tail and a cross-family machine-call await are both refused at elaboration.
- **A running handler can be cancelled across suspensions, within stated limits.** A handler running as a task can be cancelled externally via `Task.cancel`, whose counted cleanup runs before settlement and whose cleanup failures are published on `Task.awaitCleanup`. A VM machine run under a `Scope` via `VM.runAsyncScoped`/`requestScope` is cancelled by `Scope.cancelNow` across every parking VM effect (`recvE`, `recvTimeoutE`, `sendE`, `sendAllE`, `sleepE`, public `ioLeaf`): the parked registration or timer is withdrawn and the machine receives one abort, so `requestScope` yields one `.aborted reason` outcome. Task-layer suspensions (`await`/`select`, `Channel.send`/`recv`/`drain`, `Mutex`/`Semaphore`, `WaitGroup.wait`) register and withdraw their waiter entries on cancellation without granting a permit or consuming a slot, message, or wake; `Task.onCancel` registers trailing counted cleanup on an already-running task, distinct from the pre-body `Async.finally`; delivery that resolves first is not overwritten or withdrawn, and settlement is exactly-once ([05 — Cancellation](design/05-cancellation.md#cancellation-across-suspensions), [tests/cancel-handler-contract.md](../tests/cancel-handler-contract.md)). CH1 stages the open `await`/`select`, channel receive/send, mutex, semaphore and waitgroup forms; `Channel.drain` delegates to the same `recvStep` withdrawal branch and has no dedicated CH1 case, while CF-drain covers registry drain around a cancelled handle. The remaining limits: cancellation does not preempt in-flight native I/O or an arbitrary blocking `ioLeaf` (withdrawal removes the library registration and ignores late completions, while native work may still finish); non-pinned compiled `async def` `awaitOp` and native abort wiring remain out of scope (M3A, #204); a pinned-body machine's await stop/refusal is pinned through the pinned stop protocol (MA8, MA10, MA11; scope cancellation delivering a typed outcome MA9); Service `Entry.cancel`/`Handler.io` stays cooperative; and cancellation does not propagate into spawned children. A **peer-I/O failure** also ends the request: a failed body read, a stall, a peer close mid-body or a failed response send is a VM abort, which a `VM.requestScope` around the machine turns into an `aborted` outcome, so the connection closes as a transport error with nothing further attempted — bytes already sent stand — instead of sitting parked on a read whose peer is gone (D23).
- **Pinned-body machines pin awaiting, not all on-lane.** A compiled machine whose carried parameter type resolves to `LeanIn.Runtime.PinnedConn` lowers op-route awaits, spawn joins and spawn-awaits through `PinnedConn.route` helpers with empty ambient `Local` for the operation context; the first user-visible effect of a resumed pinned caller runs on the connection owner lane while internal delivery work, child steps and child callbacks may run on the completing carrier, and no all-on-lane promise is made. Stop or refused delivery registers a closed settlement item under the connection owner-stop capability before starting, settles once through the machine's abort destination on the owner lane, runs cleanup once via `Scope.exit` before settlement, and ignores late completion (MA8, MA10, MA11); scope cancellation delivering a typed outcome keeps the resumed handler and cleanup on the owner lane before settlement (MA9). Direct callers and non-pinned machines keep the ownerless `Async.awaitOp` context and the base lowering; the classifier names, `Awaitable` shapes and non-pinned generated declarations and state layout are unchanged. The route (`PinnedConn.route.run`, field list and refusal) and delivery/stop rows are pinned by `tests/machine-await-contract.md` MA1–MA11 (`nix develop -c bash tests/machine-await-contract.sh MA1`, setup `nix develop -c lake build controls`).
- `defuncEcho` is single-carrier: the accept loop, the connection's effects and its resumes run on one thread. The runtime's multi-carrier entries (`Runtime.Net.runCarriersWait`, `Runtime.Net.serveGroupCarriers`) serve with `workers=N`; the compiled example deliberately stays single-carrier. The multi-carrier reading for the spawn-await surface is SC29's: served under `runCarriersWait` with `workers = 3`, each spawn-await completion arrives at a recorded parked parent and resumes it exactly once with the child's own payload, and the same exchanges on `workers = 1` are the carrier-count detector's affirmative control.
- A spawned connection's outcome is not supervised by the example's loop (the handle is discarded): each connection's failure is handled at that connection's own boundary — an unbound send discards its failure result and does not end the path (the loop still closes the failed connection) — and reaches no other connection. A loop that must observe its children awaits their handles; a child that can end without resolving one (an end of stream before its continuation is reached) makes that wait unbounded, which is why this loop does not.
- The example has no graceful-stop path: the accept loop runs until the process is stopped, and a signal ends the process without draining connections in flight. `Listener.accept` fails once the loop is stopped, which is the loop's only terminal and the one outcome `main` reports.
