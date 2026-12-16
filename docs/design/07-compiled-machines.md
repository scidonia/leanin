# 07 — Compiled machines

A connection-driven program can be pictured as a loop: a connection arrives, the program reads a request, decides what it means, writes the answer, and reads again. This chapter is about the way that loop is written here — an `async def` body in ordinary `do` notation — and about what the compiler turns it into. In the body, `await` marks the supported runtime effects; the code between those markers is ordinary `do` code. The compiler lowers the body into a per-function state machine: a state type whose values say where the computation got to, and a generated `step` function that resumes it there ([Async:16–25](../../LeanIn/Async.lean#L16-L25), [1982–2197](../../LeanIn/Async.lean#L1982-L2197)).

## The bill for chaining continuations

Written in the runtime `Async` that [01 — Mental model](01-mental-model.md) describes, that loop is a chain: each read is a computation that finishes with its bytes, and the code after the read is a continuation the completion runs. The `hooks` argument is `Runtime.Hooks`, the registry for registrations made by `Std.Async` leaves; these `Conn` operations carry it but do not read it ([Net:49–55](../../LeanIn/Runtime/Net.lean#L49-L55)). `DefuncEcho` carries that form beside its compiled one:

```lean
partial def cpsEcho (hooks : Runtime.Hooks) (c : Runtime.Conn) :
    Task.EAsync IO.Error Unit := do
  try
    match ← Runtime.Conn.recv c hooks with
    | none    => Runtime.Conn.shutdown c hooks
    | some bs => Runtime.Conn.send c hooks bs; cpsEcho hooks c
  catch _ => pure ()
```

Every `←` in that body is a `bind`: `let x ← a; rest` becomes `bind a (fun x => rest)`, and that `fun` is a freshly allocated closure holding the rest of the body ([Task/Basic:1279–1286](../../LeanIn/Task/Basic.lean#L1279-L1286)). A read that actually has to wait costs more: it creates a `Join` cell, registers a waiter on it, and suspends; when the bytes arrive, delivery can push the waiter as an executor item, `Item.ofDeferred`, whose action rebinds the waiter's context at the worker that fires it ([Io:4104–4105,4113](../../LeanIn/Runtime/Io.lean#L4104-L4105), [Task/Basic:1070–1071,1183–1184,1224–1260](../../LeanIn/Task/Basic.lean#L1070-L1071)).

That is the pending case. Awaiting a handle whose value is already there is a fast path: the value is read and the continuation runs at once, with no registration and no queue ([Task/Basic:1432–1435](../../LeanIn/Task/Basic.lean#L1432-L1435)). The cell-and-item machinery is what a wait costs when the wait must actually happen, not a fixed price on every `await`.

The notes from an early test HTTP server describe its suspension path in exactly those terms — a `Join` cell, a waiter, an `Item`, an `Item.ofDeferred` closure, and the trip through the inject and back to a carrier — and separately describe the freshly allocated continuation closure for each client-side `←` ([async-vm:22–23](../async-vm.md#L22-L23)). Those are mechanism categories, not a breakdown of the profile below by individual allocation.

That profile comes from the per-connection drive of an early test HTTP server: about 47% of instructions in memory management, about 9% in closure application, and under 2% in the HTTP parse and write ([async-vm:15–18](../async-vm.md#L15-L18)). That server has since been dropped from the tree, so the profile is the reason the compiled form exists, not a measurement of the code in front of you ([async-vm:3](../async-vm.md#L3-L3)).

The way out is to make the suspended computation data. Instead of a closure that only the heap knows how to resume, a body becomes an inductive of states: a state carries the values the rest of the body still needs, and resuming is a call to `step` with that state. The continuation is then a constructor the compiler can see and the runtime can dispatch on — defunctionalization, a function replaced by a value that names what to run next ([async-vm:27–29](../async-vm.md#L27-L29), [Async:18–25](../../LeanIn/Async.lean#L18-L25)).

## The same echo, both ways

The echo is small enough to hold in both forms. Here is the compiled one (`recurse` loops back to the start of the body):

```lean
async def amEcho (c : LeanIn.Runtime.Conn) : Unit := do
  let req := await (LeanIn.Runtime.Io.recvRaw c 65536)
  await (LeanIn.Runtime.Io.sendAllRaw c #[req])
  recurse
```

In this body, each `await` marks a supported runtime effect. Some of those finish in the same step: `closeRaw` submits the close and returns a `Bool`, a spawn hands back its handle without waiting, and awaiting a handle that already holds its value runs the continuation immediately ([Io:4473–4475](../../LeanIn/Runtime/Io.lean#L4473-L4475), [Async:1590–1618](../../LeanIn/Async.lean#L1590-L1618), [Async:1846–1857](../../LeanIn/Async.lean#L1846-L1857), [VM:105–131](../../LeanIn/Runtime/VM.lean#L105-L131)). A read, a deadline read or a sleep suspends instead, and its completion resumes the machine.

When the read's bytes arrive, the code after that `await` runs — the write — and `recurse` ends the path and re-enters state 0 with the current values of the parameters ([Async:42–45](../../LeanIn/Async.lean#L42-L45)). The body makes no source-level recursive call: `recurse` transitions through `step` back to state 0.

The hand-written chain above is the same logic resumed through the cell-and-item path. A second representation in the tree, which a compiled body does not run on, is `VMOf ε α`, a free machine whose socket effects are constructors — `recvE`, `sendE`, `closeE` — with raise channel `ε` and abort channel always `IO.Error`; `VM α` is the compatibility abbrev `VMOf IO.Error α`, and `VMOf.runK` interprets it: each parking effect (`recvE`, `recvTimeoutE`, `sendE`, `sendAllE`, `sleepE`, public `ioLeaf`) is wrapped by a delivery-vs-cancellation first-wins guard and one scope wait, and a scope cancellation withdraws the parked registration through the withdrawable raw operations (`Io.recvWithdrawable`, `Io.sendWithdrawable`, `Io.recvTimeoutWithdrawable`, `Io.sendAllWithdrawable`), while `closeE` stays synchronous ([VM:10–58](../../LeanIn/Runtime/VM.lean#L10-L58), [VM:260–301](../../LeanIn/Runtime/VM.lean#L260-L301), [VM:365–469](../../LeanIn/Runtime/VM.lean#L365-L469)). `IntoRaise` maps a raw `IO.Error` failure into the raise channel once at its production site and `OutOfRaise` maps an uncaught raise back out at the top-level runners, both identity at `IO.Error`. A compiled machine does not run on `VMOf`: it carries its own internal abort destination `__asyncAbort : LeanIn.Async.AbortDestination` (`IO.Error → IO Unit`), distinct from `CompletionOf.fail` and never mapped into the machine's raise type `ε`, beside `__asyncDone : CompletionOf ε R`; the public `run` seeds `AbortDestination.unscoped`, a direct machine-call await inherits the caller's destination through the generated internal `runWithAbort`, and no native abort source or observer is emitted yet (M3A, #204) ([Machine:38–53](../../LeanIn/Async/Machine.lean#L38-L53), [Async:47–52](../../LeanIn/Async.lean#L47-L52)). The echo written that way stays ordinary `do`:

```lean
partial def vmEcho (c : Runtime.Conn) : Runtime.VM Unit := do
  match ← Runtime.VM.recv c with
  | some bs => Runtime.VM.send c bs; vmEcho c
  | none    => Runtime.VM.close c
```

The `VM` is a separate representation, not the engine a compiled body runs on; it appears below as a distinct benchmarked form ([async-vm:35](../async-vm.md#L35-L35), [41](../async-vm.md#L41-L41), [65–71](../async-vm.md#L65-L71)). A compiled body can still await one with `await (VM.runAsync m)`, at the cost of that interpreter step ([VM:692–698](../../LeanIn/Runtime/VM.lean#L692-L698), [async-guide:267](../async-guide.md#L267-L267)).

## What the compiler emits

A `CompletionOf ε α` is a pair of callbacks: `done : α → IO Unit` reports the result, and `fail : ε → IO Unit` reports a raise in the machine family's raise type; `Completion α` is the abbreviation `CompletionOf IO.Error α` ([Machine:43–47](../../LeanIn/Async/Machine.lean#L43-L47)). `CompletionOf` keeps those two public fields; a compiled machine also carries a separate internal abort destination `AbortDestination := IO.Error → IO Unit`, distinct from `CompletionOf.fail` and never mapped into `ε` ([Machine:52–60](../../LeanIn/Async/Machine.lean#L52-L60)). A `RawCell α` is a one-slot, first-wins result cell whose waiters are callbacks run directly on the resolving thread ([VM:91–95](../../LeanIn/Runtime/VM.lean#L91-L95), [VM:100–131](../../LeanIn/Runtime/VM.lean#L100-L131)). Compiling the echo emits six declarations and one inductive. An earlier scratch module containing only that declaration printed the shape below before the internal abort destination and the generated `runWithAbort` and `spawnAwait` were added; current states carry both `__asyncDone : CompletionOf ε R` and `__asyncAbort : LeanIn.Async.AbortDestination` beside their live fields, and the current declaration set adds `runWithAbort` (the authored visibility), the internal `spawnWithAbort`/`spawnAwaitWithAbort` with-abort spawn runners, and `spawnAwait`:

```text
amEcho : Runtime.Conn → Task.EAsync IO.Error Unit
amEcho.run : Runtime.Conn → Async.Completion Unit → IO Unit
amEcho.spawn : (Task.Item → BaseIO Unit) → Runtime.Conn → IO (Runtime.RawCell (Except IO.Error Unit))
amEcho.step : Runtime.Conn → amEcho.St → IO Unit
inductive amEcho.St : Type
number of parameters: 0
constructors:
amEcho.St.s1 : Async.Completion Unit → ByteArray → amEcho.St
amEcho.St.s0 : Async.Completion Unit → amEcho.St
```

In that earlier output, state 0 is where the body starts and its one field, `Async.Completion Unit`, carries the callbacks that report the machine's end. It submits the read, and the read's resume jumps to state 1 carrying the bytes that arrived. State 1 submits the write, and the write's completion jumps back to state 0. Current states carry the completion as `__asyncDone : CompletionOf ε R` with `__asyncAbort : LeanIn.Async.AbortDestination` beside it in every state. The fields come from a liveness analysis over the body: a variable bound before a suspension and used after it becomes a field, and one that is dead at the suspension is dropped ([Async:20–25](../../LeanIn/Async.lean#L20-L25), [Async:1989–2007](../../LeanIn/Async.lean#L1989-L2007)).

Two parts of the shape are worth naming. The connection is not a field: it is the first argument of `step` and `run`, passed along on each jump, and the compiler refuses to make it a state field ([Async:515](../../LeanIn/Async.lean#L515-L515), [Async:1331](../../LeanIn/Async.lean#L1331-L1331)). The completion and the internal abort destination are fields in every state, including state 0 — `__asyncDone : CompletionOf ε R` and `__asyncAbort : LeanIn.Async.AbortDestination` — so a body that loops forever simply keeps them unused; `return` and `throw` are what call the completion record ([Async:56–57](../../LeanIn/Async.lean#L56-L57), [Async:2039–2040](../../LeanIn/Async.lean#L2039-L2040), [Async:1766–1789](../../LeanIn/Async.lean#L1766-L1789)). And `step` itself is an ordinary `IO` function — the state is passed in and a resume callback calls `step` again — which is why a suspension needs no cell (where that callback runs is the subject of "Where a continuation resumes" below) ([Async:2210–2219](../../LeanIn/Async.lean#L2210-L2219), [Async:1766–1821](../../LeanIn/Async.lean#L1766-L1821)).

A machine that returns a value shows the result type in the same two places. `amChunk` reads one request, echoes it, and returns the bytes:

```lean
async def amChunk (c : LeanIn.Runtime.Conn) : ByteArray := do
  let bs := await (LeanIn.Runtime.Io.recvRaw c 65536)
  await (LeanIn.Runtime.Io.sendAllRaw c #[bs])
  return bs
```

```text
amChunk.run : Runtime.Conn → Async.Completion ByteArray → IO Unit
amChunk.St.s1 : Async.Completion ByteArray → ByteArray → amChunk.St
amChunk.St.s0 : Async.Completion ByteArray → amChunk.St
```

That `amChunk` dump predates the internal abort destination and shows only the completion field. The current generated surface has a public `run` that takes the connection, the authored parameters and the completion (`CompletionOf ε T`) and seeds state 0's `__asyncAbort` with `AbortDestination.unscoped`; the generated internal `runWithAbort` takes the same completion plus an `AbortDestination`; the generated internal `spawnWithAbort`/`spawnAwaitWithAbort` take the public spawn/spawnAwait arguments plus a final `AbortDestination` and start the child through `runWithAbort` with it; and every state carries `__asyncDone : CompletionOf ε R` and `__asyncAbort : LeanIn.Async.AbortDestination` beside its live fields. The entry `name` wraps `run` as a `Task.EAsync ε T` (`ε = IO.Error` when `raises` is omitted) whose step builds a completion from the caller's continuation; `spawn` allocates a `RawCell` of `Except ε T`, pushes the machine's first step through the given push, and returns the cell; `spawnAwait` pushes the first step with the caller's completion in the callee's completion slot. Both public `spawn` and `spawnAwait` keep their base signatures and delegate to the generated internal with-abort runners with `AbortDestination.unscoped`, so direct callers seed the unscoped destination; a compiled `spawn`/`spawnAwait` call targets `spawnWithAbort`/`spawnAwaitWithAbort` with the caller state's `__asyncAbort`, so a child transport abort reaches the inherited destination directly and bypasses the parent's typed catch handlers, and the spawn completion cell is not resolved on such an abort ([Async:2234–2294](../../LeanIn/Async.lean#L2234-L2294)). `run`, `runWithAbort`, `spawnWithAbort`, `spawnAwaitWithAbort`, `spawn`, `spawnAwait`, `step` and the state type `name.St` carry the authored declaration's visibility: an explicit `private` keeps the whole family unexported even inside a `public section`, an explicit `public` exports it, and an unmodified declaration follows the ambient module/`public section` visibility; the constructors and fields are internal, and no layout is promised from one release to the next ([async-guide:118](../async-guide.md#L118-L118), [146](../async-guide.md#L146-L146)). Code that calls `run` or `spawn`, or awaits a machine, never names a constructor.

A completion callback declared inside an `async def` body — `callback <name> : <R> := do …` — is compiled according to the computed inlining policy: an unexported callback with one syntactic invocation site, no `recurse`/`halt` and a state count within the active merge bound is compiled into the enclosing machine's `St`/`step` states with no separate callback family and no `.run` call, while a kept callback (exported, multi-use, unsafe terminator, over a positive merge bound, or compiled with `LeanIn.Async.computedInlining` false) compiles beside the enclosing family to `<parent>.<name>.St`, `<parent>.<name>.step` and `<parent>.<name>.run` with the enclosing declaration's visibility ([Async:2132–2195](../../LeanIn/Async.lean#L2132-L2195)). Kept callback families are emitted in dependency order, and each callback's captures close over the callbacks it invokes; an inlined callback's captures become caller scope aliases and its locals are alpha-renamed so they cannot capture caller names, while its returns, throws and transport aborts route through the caller's continuation, fail route and `__asyncAbort`. A kept callback's state 0 carries the captured enclosing authored parameters in authored order (the carried connection stays the step parameter; unused parameters are dropped), then the direct continuation fields `__asyncDone : R → IO Unit`, `__asyncFail : ε → IO Unit` and `__asyncAbort : LeanIn.Async.AbortDestination` ([Async:2062–2093](../../LeanIn/Async.lean#L2062-L2093)). No kept callback state carries a `CompletionOf` field, a kept callback's `run` takes those direct continuations `(c : C) (captures…) (__asyncDone : R → IO Unit) (__asyncFail : ε → IO Unit) (__asyncAbort : AbortDestination) : IO Unit`, and the family emits no `name` entry, `spawn`, `spawnAwait` or `runWithAbort` ([Async:2165–2195](../../LeanIn/Async.lean#L2165-L2195)). `return e` applies `__asyncDone e` and `throw e` applies `__asyncFail e` directly, with an enclosing `try` routing to its handler state ([Async:1772–1789](../../LeanIn/Async.lean#L1772-L1789)). Kept callback constructors and fields, and the merged caller states of inlined callbacks, are internal layout, not promised across releases.

The `RawCell` returned by `spawn` is the raw counterpart of the `Join` cell from [01 — Mental model](01-mental-model.md). Unlike a task handle, its waiters are callbacks run directly by the resolving thread; task-handle waiters are delivered as executor items ([VM:91–95](../../LeanIn/Runtime/VM.lean#L91-L95), [VM:100–131](../../LeanIn/Runtime/VM.lean#L100-L131), [Task/Basic:1183–1184](../../LeanIn/Task/Basic.lean#L1183-L1184)).

## Writing a body

Every declaration has the same shape: one carried parameter, then the threaded ones, then a result type, and an optional `raises E` clause after the result type selects the machine family's raise type `ε` (`IO.Error` when omitted). In `async def amEcho (c : LeanIn.Runtime.Conn) : Unit := do`, the first parameter is the value the machine is about — a connection for a connection loop, a listener for an accept loop — and its type is the type `step` and `run` take. Each later parameter is threaded: it is a field of state 0 and of every later state that needs it, and `recurse` passes its current value back to state 0. A parameter the body never rebinds keeps its value across iterations; one it rebinds advances ([Async:18–25](../../LeanIn/Async.lean#L18-L25), [async-guide:19–20](../async-guide.md#L19-L20)). `amDelayed`, below, has one carried connection and two threaded parameters: `c` is the carried connection, while `clock` and `d` are threaded through every state so they can be passed back to state 0 through `recurse` ([Async:18–25](../../LeanIn/Async.lean#L18-L25), [Async:1354–1356](../../LeanIn/Async.lean#L1354-L1356)). A body can instead take `LeanIn.Async.Op.Interface` as its carried type: an interface containing read, send, send-all and close operations, so the same machine can name those effects without taking a concrete `Conn` ([Op:12–47](../../LeanIn/Async/Op.lean#L12-L47), [Machine:65–68](../../LeanIn/Async/Machine.lean#L65-L68)).

Inside the body, a `let` without an `await` is inlined into the current state, a bare statement is an action sequenced with `>>=`, and `if`, `match`, `while`, `for`, `break` and `continue` become transitions between states, and a `try B catch e => H` (or `catch _ => H`) item redirects the fail channel of `B` to the handler's entry state ([Async:27–45](../../LeanIn/Async.lean#L27-L45), [Async:1792–1824](../../LeanIn/Async.lean#L1792-L1824), [Async:1366–1372](../../LeanIn/Async.lean#L1366-L1372)).

A binding from a classified effect — one of the fixed list of awaited forms in "What you can await" below — takes that effect's result type: bytes for a read, `Except IO.Error Unit` for a write. So most bindings need no annotation. If a live state field's type cannot be inferred from the effect or its uses, compilation reports the field and asks for an ascription (`async: cannot determine the type of state field …`); `let first : ByteArray := await (amChunk.run c)` shows the form ([Async:1317–1344](../../LeanIn/Async.lean#L1317-L1344), [Async:1492–1510](../../LeanIn/Async.lean#L1492-L1510), [Async:1492–1510](../../LeanIn/Async.lean#L1492-L1510)). An ascription is checked against the bound value, not merely recorded ([Async:1492–1510](../../LeanIn/Async.lean#L1492-L1510)).

A loop is a small graph of states. `while` compiles to a head state that tests the condition and an exit state that holds the code after the loop; the body jumps back to the head, `break` jumps to the exit, and `continue` jumps to the head, which is why both must end their path ([Async:1898–1935](../../LeanIn/Async.lean#L1898-L1935), [Async:1936–1945](../../LeanIn/Async.lean#L1936-L1945)). The counter in this machine is a field: it is bound before a suspension and read after it, so each iteration's state carries its current value.

```lean
async def amLoop (c : LeanIn.Runtime.Conn) : Unit := do
  let i : Nat := 0
  while i < 3 do
    await (LeanIn.Runtime.Io.sendAllRaw c #[s!"msg{i}\n".toUTF8])
    let i := i + 1
  await (LeanIn.Runtime.Io.closeRaw c)
```

When the code after an `if` or `match` suspends again, it is compiled once into a shared state both arms jump to; a tail that does not suspend is inlined into each arm instead ([Async:1963–1973](../../LeanIn/Async.lean#L1963-L1973), [Async:1951–1961](../../LeanIn/Async.lean#L1951-L1961)).

Every path ends in one of a few ways: `recurse` for another round, `return e` for the result, `throw e` for the error, `halt` to stop the machine, or `break`/`continue` inside a loop. A `try B catch e => H` catches a `throw` or await fail-slot failure raised in `B`; the handler receives `e : ε`, the machine continues after the `try`, a throw in `H` re-raises to the enclosing fail channel, and nested `try`s shadow within their body. A `throw` in a `close` tail stays terminal and an enclosing `try` does not catch it; a `try` inside the close tail is refused at elaboration. A close is different: it is a tail effect, the last effect on a path, and only pure statements or a completion may follow ([Async:1732–1761](../../LeanIn/Async.lean#L1732-L1761), [Async:1846–1868](../../LeanIn/Async.lean#L1846-L1868)). A bound close hands its `Bool` to that pure tail, which may branch on the result before the path finishes; `amDelayed` uses it to return or throw ([Async:42–45](../../LeanIn/Async.lean#L42-L45), [Async:1846–1857](../../LeanIn/Async.lean#L1846-L1857)). An unbound close is made loud: the generated code throws if the loop refused the submission ([Async:1853–1857](../../LeanIn/Async.lean#L1853-L1857)). A path that simply runs out is rejected — `async: a path does not end in recurse, a close, or halt` — and so is a `return` or `throw` with items after it ([Async:1766–1789](../../LeanIn/Async.lean#L1766-L1789)).

A machine can wait on a clock it is given. The read in `amDelayed` is untimed; its ordinary `clock` parameter supplies only the following `sleepRaw`, so a virtual clock can advance that wait ([Clock:14–23](../../LeanIn/Runtime/Clock.lean#L14-L23), [Io:4461–4468](../../LeanIn/Runtime/Io.lean#L4461-L4468)). This one-shot machine reads, sleeps on the injected clock, writes, and closes:

```lean
async def amDelayed (c : LeanIn.Runtime.Conn) (clock : LeanIn.Runtime.Clock)
    (d : Std.Time.Millisecond.Offset) : Unit := do
  let bs := await (LeanIn.Runtime.Io.recvRaw c 65536)
  await (LeanIn.Runtime.Io.sleepRaw clock.schedule d)
  await (LeanIn.Runtime.Io.sendAllRaw c #[bs])
  let closed := await (LeanIn.Runtime.Io.closeRaw c)
  if closed then return () else throw (IO.userError "amDelayed: the loop refused the close")
```

`amStall`, in the same module, races the read instead: `recvTimeoutRaw` resumes with `none` for a stalled read, `some (.ok none)` for end of stream, `some (.ok (some bytes))` for data, and `some (.error e)` for a transport failure, and the body decides which of those closes and which raises ([Machines:32–50](../../LeanIn/Test/Machines.lean#L32-L50), [Io:4494–4526](../../LeanIn/Runtime/Io.lean#L4494-L4526)).

A body may also declare completion callbacks at its top level: `callback <name> : <R> := do …`, invoked in await position as `await (callback <name>)` from the enclosing body or acyclically from another declared callback; invocation takes no arguments, and the bound value has the callback's declared result type ([Async:283–296](../../LeanIn/Async.lean#L283-L296)). Eligible unexported single-use callbacks are compiled into the enclosing machine under the computed inlining policy, while kept callback families are emitted in dependency order; a cycle among declared callbacks is refused with a named diagnostic. The callback body shares the enclosing declaration's raise type `ε` and has no `raises` clause: it may await only machines of the same raise family (a cross-family await is refused with a diagnostic naming the callback, the enclosing declaration, the callee and both raise types), and a `throw` of another type fails against `__asyncFail : ε → IO Unit` ([Async:2111–2125](../../LeanIn/Async.lean#L2111-L2125)). It captures the enclosing declaration's authored parameters that its body or declared result type uses, in authored order and closed over invoked callbacks and captured-parameter type dependencies; the carried connection is passed as the step parameter rather than captured, and capturing an enclosing local binding is refused ([Async:2062–2093](../../LeanIn/Async.lean#L2062-L2093)). Callback declarations are top-level items only: nested declarations, duplicate names, unknown invocations, invocation arguments and callback invocation cycles are refused with named diagnostics ([Async:2051–2080](../../LeanIn/Async.lean#L2051-L2080), [Async:2154–2158](../../LeanIn/Async.lean#L2154-L2158)). A `callback reap` of the Process.reap shape — await the publication join, cancel and await an internal task, read the slot, and throw a typed teardown failure on a delivered handle — compiles according to that policy (inlined when unexported, single-use, non-recursing and within the merge bound; kept otherwise) and pairs byte-for-byte with a hand-written reference CPS body in `tests/machine-composition-contract.md` (MC1, MC2; MC7 pairs an acyclic callback-to-callback invocation) and `tests/machine-inlining-contract.md` (MI5 pairs the two-wrapper control); the generated layout is internal and the semantics are stated in [12 — The machine spec](12-machine-spec.md).

## What you can await

The classifier accepts a closed set of syntax forms. The naming convention for these forms and the per-verb awaitability table for the whole effect surface are stated once in [the interface page](../interface.md#naming-and-awaitability). It knows the built-in socket, timer, cell, machine, callback and interface cases; `awaitOp` takes its result type from the selected `Awaitable`, so a bound value live across a suspension needs an ascription ([Async:636–725](../../LeanIn/Async.lean#L636-L725), [Async:547–614](../../LeanIn/Async.lean#L547-L614), [Async:1317–1344](../../LeanIn/Async.lean#L1317-L1344), [Async:1492–1510](../../LeanIn/Async.lean#L1492-L1510)). The everyday forms are the socket and timer operations:

| form                                                           | resumes with                                     |
| -------------------------------------------------------------- | ------------------------------------------------ |
| `Io.recvRaw c size`                                            | `ByteArray`; end of stream closes the connection |
| `Io.recvTimeoutRaw c sched d size`, `Io.recvStallRaw c d size` | `Option (Except IO.Error (Option ByteArray))`    |
| `Io.sendRaw c bs`, `Io.sendAllRaw c chunks`                    | `Except IO.Error Unit`                           |
| `Io.closeRaw c`                                                | `Bool`                                           |
| `Io.sleepRaw sched d`                                          | `Unit`                                           |
| `Io.acceptRaw l push`                                          | `Except IO.Error Conn`                           |

The rest are for composing machines and for extension:

| form                                                                             | resumes with                     |
| -------------------------------------------------------------------------------- | -------------------------------- |
| `Foo.run c …`                                                                    | the callee's result              |
| `Foo.spawn push c …`                                                             | `RawCell (Except ε T)`           |
| `RawCell.new`, `RawCell.await h`, `RawCell.resolve cell v`                       | `RawCell α`, `α`, `Unit`         |
| `Runtime.selectRaw h0 h1` ([VM:133–149](../../LeanIn/Runtime/VM.lean#L133-L149)) | `Nat × α`                        |
| `VM.runAsync m`                                                                  | the interpreted machine's result |
| `Op.read`/`send`/`sendAll`/`close` on an `Op.Interface`                          | the interface's result types     |
| `Machine.awaitOp push op`                                                        | the selected `Awaitable` result  |
| `callback <name>` (declared in the same body)                                    | the callback's declared result type |

Anything else in `await` position is rejected with `async: unsupported effect in await` ([Async:1869](../../LeanIn/Async.lean#L1869-L1869)). Two public effect extensions are part of the surface: `awaitOp`, which hands a pending computation to a backend-selected `Awaitable` instance, and another compiled machine, through its generated `run` or `spawn` ([Machine:72–89](../../LeanIn/Async/Machine.lean#L72-L89), [async-guide:354](../async-guide.md#L354-L354)). A machine call is checked by provenance, not by shape: the generator tags the `run` and `spawn` it writes, and a hand-written function named `run` is refused even when a matching state type exists, because accepting anything shaped like `run` would let a function with no completion contract suspend the machine ([async-guide:126](../async-guide.md#L126-L126), [Async:855–892](../../LeanIn/Async.lean#L855-L892), [Async:893–951](../../LeanIn/Async.lean#L893-L951), [Async:2295–2300](../../LeanIn/Async.lean#L2295-L2300)).

## Machines calling machines

A machine calls another by awaiting its `run`; the lowering invokes the callee's generated internal `runWithAbort` with a completion record — the caller's continuation as `done`, the caller's failure route as `fail` — and the caller state's `__asyncAbort`, so the callee's `done` is the caller's next state, its `fail` is the caller's failure channel, and the abort destination is inherited unchanged. A machine-call await shares the caller's raise type `ε` (one raise type per machine family), so the callee's fail slot is the caller's without re-encoding; a callee declaring a different `raises E` is refused at the await. No cell and no delivery item sit between them, so the callee's completion runs the caller's continuation directly ([Async:1556–1564](../../LeanIn/Async.lean#L1556-L1564), [async-guide:106](../async-guide.md#L106-L106)). `amParent` reads two answers by calling the `amChunk` defined above twice:

```lean
async def amParent (c : LeanIn.Runtime.Conn) : Unit := do
  let first : ByteArray := await (amChunk.run c)
  let second : ByteArray := await (amChunk.run c)
  await (LeanIn.Runtime.Io.sendAllRaw c #[first, second])
  recurse
```

A kept declared callback is invoked through its direct-continuation entry rather than the `CompletionOf` machine-call path; an eligible inlined callback is compiled into the caller's states at its call site and has no `.run` family or call. For a kept callback, `await (callback <name>)` from the enclosing body or acyclically from another declared callback lowers to `<parent>.<name>.run c captures… (fun v => …) (fail continuation) __asyncAbort`, so no `CompletionOf` record, cell, spawn or `Task.EAsync` value sits at the call site, and the callback's `run` carries the same `[IntoRaise ε] [OutOfRaise ε]` evidence as its `step` ([Async:1578–1589](../../LeanIn/Async.lean#L1578-L1589)). A callback invocation inside an enclosing `try` routes its fail continuation to the handler; otherwise it routes to the enclosing machine's failure channel.

A spawn is the other composition: it lets the parent submit two child computations before awaiting either result. `Foo.spawn push c …` allocates a `RawCell`, pushes the machine's first step through `push`, and returns the cell without waiting for the child; `await (RawCell.await h)` is the join ([Async:1603–1606](../../LeanIn/Async.lean#L1603-L1606), [Async:2279–2286](../../LeanIn/Async.lean#L2279-L2286)). Here each child sleeps on the clock and returns a payload, and the parent spawns two of them before it joins either:

```lean
async def amAfter (c : LeanIn.Runtime.Conn) (clock : LeanIn.Runtime.Clock)
    (d : Std.Time.Millisecond.Offset) (payload : ByteArray) : ByteArray := do
  await (LeanIn.Runtime.Io.sleepRaw clock.schedule d)
  return payload

async def amBoth (c : LeanIn.Runtime.Conn) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : ByteArray := do
  let slow : LeanIn.Runtime.RawCell (Except IO.Error ByteArray) :=
    await (amAfter.spawn push c clock 25 "slow".toUTF8)
  let fast : LeanIn.Runtime.RawCell (Except IO.Error ByteArray) :=
    await (amAfter.spawn push c clock 1 "fast".toUTF8)
  let first : Except IO.Error ByteArray := await (LeanIn.Runtime.RawCell.await fast)
  let second : Except IO.Error ByteArray := await (LeanIn.Runtime.RawCell.await slow)
  match first with
  | .error e => throw e
  | .ok a =>
    match second with
    | .error e => throw e
    | .ok b => return a ++ b
```

Both children are submitted through `push` before the parent waits on either; their timer waits can overlap if the supplied `push` runs both first steps while those timers are pending. A child's failure arrives as `.error` in its cell, and this parent rethrows it instead of discarding it.

`selectRaw` races two cells of one type: the first to resolve resumes the waiter with its index and value, and the other's resolution is ignored — the selector does not cancel the other producer ([VM:118–149](../../LeanIn/Runtime/VM.lean#L118-L149)). The guide's timer example is a case where the loser's timer still fires ([async-guide:253](../async-guide.md#L253-L253)); the code does not promise more than that for an arbitrary producer, and a producer that must stop needs its own cancellation, which [05 — Cancellation](05-cancellation.md) covers.

**Consumer contracts when an arm has effects.** The first-wins claim discards a mid-completion loser's result, and a losing read's bytes were consumed and are dropped ([Net:1054–1057](../../LeanIn/Runtime/Net.lean#L1054-L1057)), so a raced arm with side effects must stash its outcome in a `Task.Join` cell before the arm returns and the consumer awaits that retained cell instead. A parked losing read is never reticketed: a fresh read admitted while a loser is parked retickets the connection's read slot to itself, and the earlier parked read never completes ([Net:1067–1071](../../LeanIn/Runtime/Net.lean#L1067-L1071), [Net:1203–1207](../../LeanIn/Runtime/Net.lean#L1203-L1207)). The consumer case that engineered and verified both contracts is `packages/transport-leanin/TransportLeanin/H2/Outbound.lean` in `scidonia/sc-http-lean` at revision `200560a` (`race2ReadArm` `:1017-1028`, `laneLoop` outstanding-read threading `:1312-1365`; cited by path and revision because its line numbers belong to that revision).

**Native heterogeneous select is a Task-layer operation beside these machine primitives.** `LeanIn.Runtime.select` over `SelectArm` cell and timer arms ([VM:250–261](../../LeanIn/Runtime/VM.lean#L250-L261)) returns `Task.Async ρ` and is awaited through `awaitOp`/`Machine.awaitOp`, not through the classifier's `selectRaw` form; `LeanIn/Async.lean`'s recognized names are unchanged. Unlike `selectRaw` over two same-typed `RawCell`s, it selects among heterogeneous `Task.Join` cell arms and timer arms mapped into one common result type with no winner index, takes one shared first-wins claim with list order among already-ready cell arms, and withdraws losing cell waiter registrations and timer wheel entries synchronously before the winning continuation; withdrawing a waiter leaves the cell's producer uncancelled and the losing cell's value available. The persistent-read probe ([tests/persistent-read-probe.md](../../tests/persistent-read-probe.md), PR1–PR2) is pinned green: it measures `Join.value?` live payloads and `Join.waiterCount` retained waiters at deterministic quiescent checkpoints before one persistent read resolves, with affirmative pre-resolution controls and 64 repeated losing cycles (`maxRetainedWaiters <= 1`), clearing the replacement selection API against the bounded-waiter rule. Its limits are stated there: it measures quiescent checkpoints in-process, not memory growth, elapsed time, live-clock timing or private waiter state, and the old selection path remains until cutover; `selectRaw`, its consumer-effect contract, and `timerRaw` are unchanged.

## Results, failure, and running it

A declaration's result type is what `return` delivers and what an uncaught `throw` reports as `.error`. The entry `name` is a `Task.EAsync ε T` (`IO.Error` when `raises` is omitted), so a caller gets `Except ε T`; a body that ends in `recurse` or `halt` may never call its completion at all, which is the right shape for a connection loop started for its side effects and never awaited ([Async:1828–1830](../../LeanIn/Async.lean#L1828-L1830), [Async:1769–1771](../../LeanIn/Async.lean#L1769-L1771), [async-guide:31](../async-guide.md#L31-L31)). A `try body catch e => handler` compiles into the machine form over the fail channel: it catches a `throw` or await fail-slot failure raised in its body extent, runs the handler with `e : ε`, then continues after the `try`; a handler `throw` re-raises, nested `try`s shadow, and a `throw` in a `close` tail remains terminal and is not caught by an enclosing `try` ([async-guide:362](../async-guide.md#L362-L362)). A native transport abort from an awaited `Op.read`/`Op.send`/`Op.sendAll` is not an await fail-slot delivery: it invokes the inherited `__asyncAbort` destination directly and a compiled `try`/`catch` does not catch it ([native-abort-contract](../../tests/native-abort-contract.md)). A machine-call await across different raise families is refused at compile time; cross families through the value channel (`Task.EAsync` / `attempt`).

There are three public ways to start one. `Runtime.run e (name args)` drives the entry computation on an executor and returns its `Except ε T` ([Runtime/Basic:807–811](../../LeanIn/Runtime/Basic.lean#L807-L811)). `name.run c completion` runs the machine from state 0 on the calling step and hands you the terminal `CompletionOf ε T` callbacks, seeding `__asyncAbort` with `AbortDestination.unscoped`; the generated internal `name.runWithAbort c completion abort` takes the caller's `AbortDestination` instead. `name.spawn push …` passes its first step to the supplied push function and gives you the `RawCell`; `spawn` and `spawnAwait` keep their public signatures and delegate to the generated internal `spawnWithAbort`/`spawnAwaitWithAbort` with `AbortDestination.unscoped` for direct callers, while a compiled `spawn`/`spawnAwait` call targets those with-abort runners with the caller state's `__asyncAbort` ([Async:2234–2294](../../LeanIn/Async.lean#L2234-L2294)). For observation, the existing `CompletionOf` callbacks and the `AbortDestination` passed to `runWithAbort` are the public surface — no separate observer type is emitted; the acceptance case installs one designated recorder as those callbacks. Cleanup there uses the existing public opaque `Runtime.Scope` API: the generated parent registers a successful cleanup with `Runtime.Scope.onExit scope act` before awaiting its child, and the observer's completion and abort callbacks call `Scope.exit scope` before recording settlement, so cleanup runs once before settlement on ordinary-raise and transport-abort paths. This is acceptance-case registration through the public `Scope` API, not a compiled bracket/finalizer syntax; compiled bracket/finalizer integration and cleanup-failure policy remain planned. `DefuncEcho` uses the second: the accept loop starts one machine per connection with a completion that reports a failure and otherwise does nothing ([DefuncEcho:127–134](../../LeanIn/Exe/DefuncEcho.lean#L127-L134)).

```lean
def detached : LeanIn.Async.Completion Unit :=
  { done := fun _ => pure (), fail := fun e => IO.eprintln s!"defuncEcho: {e}" }
```

Inside a compiled body, a machine is awaited through `run`; awaiting the entry `name` is not a classified effect ([async-guide:361](../async-guide.md#L361-L361)).

A failure has exactly one cleanup owner, which keeps a connection from being closed twice or left open. A completion the loop reports as failed is closed by the loop, which raises if the shim refuses the close; a submission the loop refuses immediately is closed by the primitive that made it, because no completion will ever arrive; an end of stream is closed by the machine, which also raises on a refused close ([async-guide:326–330](../async-guide.md#L326-L330), [Io:2124–2137](../../LeanIn/Runtime/Io.lean#L2124-L2137), [4128–4135](../../LeanIn/Runtime/Io.lean#L4128-L4135), [4302–4311](../../LeanIn/Runtime/Io.lean#L4302-L4311)). The generated read arm follows that split: its end-of-stream branch closes, and its error branch does nothing because the loop has already closed ([Async:1498–1520](../../LeanIn/Async.lean#L1498-L1520)).

## Where a continuation resumes

A raw operation takes a callback and calls it with the result; there is no cell to resolve ([Io:4155–4157](../../LeanIn/Runtime/Io.lean#L4155-L4157), [4165](../../LeanIn/Runtime/Io.lean#L4165)). Where that callback runs depends on the connection. With a delivery route installed, the raw completion is wrapped in an executor item and pushed through it, so it runs as a step on a carrier; with none, it runs inline on the loop thread that completed the operation ([Io:730–731](../../LeanIn/Runtime/Io.lean#L730-L731), [731–733,755–759](../../LeanIn/Runtime/Io.lean#L731-L733), [4267–4274](../../LeanIn/Runtime/Io.lean#L4267-L4274)). The group listener's serving wrapper installs such a route before the body's first step; the plain accept operations do not ([Io:4007–4011](../../LeanIn/Runtime/Io.lean#L4007-L4011), [4024–4028](../../LeanIn/Runtime/Io.lean#L4024-L4028), [778–786](../../LeanIn/Runtime/Io.lean#L778-L786), [Net:89](../../LeanIn/Runtime/Net.lean#L89)).

`DefuncEcho` is the no-route example. Its accept loop uses `Runtime.Listener.accept`, whose plain accept path does not install a delivery route ([DefuncEcho:130–134](../../LeanIn/Exe/DefuncEcho.lean#L130-L134), [Net:49–55](../../LeanIn/Runtime/Net.lean#L49-L55), [Io:4007–4011](../../LeanIn/Runtime/Io.lean#L4007-L4011)). In this single-carrier example, the accept loop, the connection's effects and the raw resumes run on the driver thread ([async-guide:365](../async-guide.md#L365-L365)). The thread-ID check records, in this tested scenario, each child's completion thread equal to its parent's resume thread, with both equal to the driver's ([executor-contract:4263–4269](../../tests/executor-contract.sh#L4263-L4269)). This loop-thread behaviour belongs to a connection with no delivery route installed, not to raw delivery as such.

## What the measurements show

These measurements were taken in stages on that early test HTTP server ([async-vm:3](../async-vm.md#L3-L3)). Each row measures the delivery mechanism or the `VM` interpreter; none of them measures a machine the `async` compiler emitted. Here `C` is the number of connections and `p50` is median latency; an instructions/request figure is the instruction-count profile for one request.

| what was measured                     | construction                                                                                        | result                                                                                                                                               |
| ------------------------------------- | --------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| raw delivery against the chained echo | plain TCP echo, comparing the continuation-passing echo with raw delivery                           | 67.4k → 29.7k instructions/request (−56%); C=32 throughput +27% ([async-vm:35](../async-vm.md#L35-L35))                                              |
| the echo in the `VM` monad            | the same echo written as `do` in `VM`                                                               | 30.9k instructions/request, within about 6% of the hand-written raw echo; C=32 +22% over the chained echo ([async-vm:41](../async-vm.md#L41-L41))    |
| the connection loop in the `VM`       | the test HTTP/1.1 server's `serveConn` connection loop against its `VM` form, on the HTTP benchmark | 200,794 → 106,749 instructions/request (−47%); C=32 25,210 → 44,140 req/s (+75%); C=32 p50 1,223 → 658 µs ([async-vm:65–71](../async-vm.md#L65-L71)) |

Read them for what they are. The first two rows compare delivery mechanisms on an echo with two suspensions and no request protocol; the third includes the test server's request layer, which is why its percentage is smaller ([async-vm:81](../async-vm.md#L81-L81)). The compiler was validated for correctness — the echo first, keep-alive, then that server's actual connection drive — but no row measures a machine the compiler emitted, so the instruction counts say what the mechanism and the interpreter cost, not what a compiled body costs ([async-vm:49](../async-vm.md#L49-L49)). The measurement notes offer a rough attribution of the −47%: about 23 points from removing the stall timeout and about 30 from the delivery VM, with the no-timeout spike at ~154k → 107k instructions/request ([async-vm:73](../async-vm.md#L73-L73)). The notes label these results experiment-quality, and the test server used for the connection-drive measurement is no longer in the tree ([async-vm:3](../async-vm.md#L3-L3), [84](../async-vm.md#L84-L84)).

## When to use it

Write an `async def` when the body is a connection, request or handler loop over the classified effects; that is the shape the compiler is designed for, and the examples in this chapter are the shapes such a loop takes ([Async:16–25](../../LeanIn/Async.lean#L16-L25)). Use the runtime `Async` when you need an effect outside the set: `Async.ofIO` lifts an `IO` action, but it runs the action inline, so a blocking action blocks the carrier that fires the step ([Task/Basic:1288–1291](../../LeanIn/Task/Basic.lean#L1288-L1291)). A dynamic effect can stay inside a compiled body through `await (VM.runAsync m)`, at the cost of that interpreter step ([async-guide:267](../async-guide.md#L267-L267), [VM:692–698](../../LeanIn/Runtime/VM.lean#L692-L698)).

The limits are the ones stated above, collected: the effect set is closed; a `try` in a close tail and a cross-family machine-call await are refused at elaboration rather than silently re-encoded; a declared callback shares its enclosing raise family and refuses a local capture, nested declarations, duplicate names, invocation arguments and cyclic callback invocations, while a declared callback body may invoke another declared callback acyclically with dependency-ordered emission and captures closed over invoked callbacks; callback bodies are compiled by the computed inlining policy: an unexported single-use callback without `recurse`/`halt` within the active merge bound is compiled into its caller's states, while exported, multi-use, unsafe-terminator and over-bound callbacks keep their separate families; the compiler options `LeanIn.Async.reportInlining`, `LeanIn.Async.computedInlining`, `LeanIn.Async.mergeBound` and `LeanIn.Async.pruneDeadCaptures` are diagnostic and policy options, not effect verbs or attributes, and no awaitability table row changes; `LeanIn.Async.computedInlining` false keeps every callback, `LeanIn.Async.mergeBound` defaults to `0` (no bound applied; positive bounds are opt-in) and `LeanIn.Async.pruneDeadCaptures` defaults to `false` (threaded captures are retained in every state as the documented threaded-parameter cost; opt-in pruning drops a dead capture from states of a non-recursing family), both recorded in `docs/PERFORMANCE.md` §11 and pinned by `tests/machine-inlining-contract.md`; compiled bracket/finalizer integration and cleanup policy are not implemented, and `Process.withSpawn`/`Process.withSpawnPinned` keep their CPS `reap`; the state layout and constructor names are internal and not promised; the implementation is experiment-quality — the measurement notes mark the `VM`, the raw delivery path and the `DefuncEcho` example that way, validated on an echo and on the actual connection drive of the early test HTTP server, so read them as a working engine, not a hardened one; the loop-thread behaviour of a raw resume holds only where no delivery route is installed; and the `VM` interpreter runs its client on the loop thread, which suits the single-carrier driver and needs thought for more than one carrier ([async-guide:354](../async-guide.md#L354-L354), [118](../async-guide.md#L118-L118), [async-vm:3](../async-vm.md#L3-L3), [49](../async-vm.md#L49-L49), [83–84](../async-vm.md#L83-L84), [Io:4155–4157](../../LeanIn/Runtime/Io.lean#L4155-L4157)).

[08 — Service](08-service.md) shows `Handler.machine` taking a service `Runner`: the shell calls it with the executor push, an accepted request and a `Completion`, and its body calls the generated `run` with the request's `Conn` and that completion ([Service:588–589](../../LeanIn/Async/Service.lean#L588-L589), [609–613](../../LeanIn/Async/Service.lean#L609-L613)).

### From the systems side

Read a compiled machine as a coroutine lowered to a tagged state: `step` switches on the tag, and `run` starts it at state 0. A raw I/O callback resumes the generated continuation, which calls `step` with the saved state; a connection route can enqueue that callback as an executor item, while a connection without one runs it inline on the loop thread ([Async:1347–1352](../../LeanIn/Async.lean#L1347-L1352), [Io:730–731](../../LeanIn/Runtime/Io.lean#L730-L731), [731–733,755–759](../../LeanIn/Runtime/Io.lean#L731-L733)). The saved frame is a constructor carrying the live values, and a machine-to-machine call passes the caller's continuation through the callee's `runWithAbort` with the caller's `__asyncAbort`, so composing two machines allocates no cell ([Async:1556–1564](../../LeanIn/Async.lean#L1556-L1564)).

### From the Lean side

`name.St` is an inductive, `name.step` a `partial def` taking the connection and a state and returning `IO Unit`, `name.run` a public function ending in a `CompletionOf ε` and seeding `AbortDestination.unscoped`, the internal `name.runWithAbort` a function taking a `CompletionOf ε` plus an `AbortDestination`, the internal `name.spawnWithAbort`/`name.spawnAwaitWithAbort` functions taking the public spawn/spawnAwait arguments plus a final `AbortDestination` and starting the child through `runWithAbort`, and the entry `name` an `EAsync ε R`; public `spawn`/`spawnAwait` keep their signatures and delegate to the with-abort runners with `AbortDestination.unscoped`; every state carries `__asyncDone : CompletionOf ε R` and `__asyncAbort : LeanIn.Async.AbortDestination`, and a compiled `Op` transport failure applies `__asyncAbort` directly. A declared callback adds `<parent>.<name>.St`, `.step` and `.run` beside the enclosing family: its state 0 carries the captured enclosing authored parameters in authored order followed by direct `__asyncDone : R → IO Unit`, `__asyncFail : ε → IO Unit` and `__asyncAbort : LeanIn.Async.AbortDestination` fields, and no `CompletionOf` cell or `EAsync` entry is generated for it, and callback families are emitted in dependency order; its constructors and fields are internal layout ([Async:2132–2195](../../LeanIn/Async.lean#L2132-L2195)). The compiler is a command elaborator that emits these declarations and tags the `run`, `spawn` and `spawnAwait` it writes for the provenance check ([Async:2030–2300](../../LeanIn/Async.lean#L2030-L2300), [Async:2295–2300](../../LeanIn/Async.lean#L2295-L2300)).

## References

- [06 — I/O and timers](06-io-and-timers.md): the loop, the clocks and the completion path a machine resumes through.
- [`docs/async-guide.md`](../async-guide.md): the compiled surface and the stated limits.
- [`tests/machine-inlining-contract.md`](../../tests/machine-inlining-contract.md): computed inlining graph, policy report, merge bound, capture lifetime and Process.reap-shaped two-wrapper pairing (MI1-MI6).
- [`docs/async-vm.md`](../async-vm.md): the defunctionalization record and the measurements.
- [`LeanIn/Async.lean`](../../LeanIn/Async.lean): the compiler and the declarations it generates.
- [12 — The machine spec](12-machine-spec.md): the emission contract for what the compiler emits, its migration path, and the checks pinning emit to reference CPS.
