# 07 — Compiled machines

A connection-driven program can be pictured as a loop: a connection arrives, the program reads a request, decides what it means, writes the answer, and reads again. This chapter is about the way that loop is written here — an `async def` body in ordinary `do` notation — and about what the compiler turns it into. In the body, `await` marks the supported runtime effects; the code between those markers is ordinary `do` code. The compiler lowers the body into a per-function state machine: a state type whose values say where the computation got to, and a generated `step` function that resumes it there ([Async:16–25](../../LeanIn/Async.lean#L16-L25), [1016–1035](../../LeanIn/Async.lean#L1016-L1035)).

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

Every `←` in that body is a `bind`: `let x ← a; rest` becomes `bind a (fun x => rest)`, and that `fun` is a freshly allocated closure holding the rest of the body ([Task/Basic:1279–1286](../../LeanIn/Task/Basic.lean#L1279-L1286)). A read that actually has to wait costs more: it creates a `Join` cell, registers a waiter on it, and suspends; when the bytes arrive, delivery can push the waiter as an executor item, `Item.ofDeferred`, whose action rebinds the waiter's context at the worker that fires it ([Io:4075–4076,4103](../../LeanIn/Runtime/Io.lean#L4075-L4076), [Task/Basic:1070–1071,1183–1184,1224–1260](../../LeanIn/Task/Basic.lean#L1070-L1071)).

That is the pending case. Awaiting a handle whose value is already there is a fast path: the value is read and the continuation runs at once, with no registration and no queue ([Task/Basic:1432–1435](../../LeanIn/Task/Basic.lean#L1432-L1435)). The cell-and-item machinery is what a wait costs when the wait must actually happen, not a fixed price on every `await`.

The historical record describes the removed server's suspension path in exactly those terms — a `Join` cell, a waiter, an `Item`, an `Item.ofDeferred` closure, and the trip through the inject and back to a carrier — and separately describes the freshly allocated continuation closure for each client-side `←` ([async-vm:22–23](../async-vm.md#L22-L23)). Those are mechanism categories, not a breakdown of the profile below by individual allocation.

That profile is of the removed HTTP server's per-connection drive: about 47% of instructions in memory management, about 9% in closure application, and under 2% in the HTTP parse and write ([async-vm:15–18](../async-vm.md#L15-L18)). It belongs to that server and the code as it then stood — the server is gone — and the chapter uses it as the reason the compiled form exists, not as a property of the tree in front of you ([async-vm:3](../async-vm.md#L3-L3)).

The way out is to make the suspended computation data. Instead of a closure that only the heap knows how to resume, a body becomes an inductive of states: a state carries the values the rest of the body still needs, and resuming is a call to `step` with that state. The continuation is then a constructor the compiler can see and the runtime can dispatch on — defunctionalization, a function replaced by a value that names what to run next ([async-vm:27–29](../async-vm.md#L27-L29), [Async:18–22](../../LeanIn/Async.lean#L18-L22)).

## The same echo, both ways

The echo is small enough to hold in both forms. Here is the compiled one (`recurse` loops back to the start of the body):

```lean
async def amEcho (c : LeanIn.Runtime.Conn) : Unit := do
  let req := await (LeanIn.Runtime.Io.recvRaw c 65536)
  await (LeanIn.Runtime.Io.sendAllRaw c #[req])
  recurse
```

In this body, each `await` marks a supported runtime effect. Some of those finish in the same step: `closeRaw` submits the close and returns a `Bool`, a spawn hands back its handle without waiting, and awaiting a handle that already holds its value runs the continuation immediately ([Io:4288–4290](../../LeanIn/Runtime/Io.lean#L4288-L4290), [Async:664–677](../../LeanIn/Async.lean#L664-L677), [VM:107–115](../../LeanIn/Runtime/VM.lean#L107-L115)). A read, a deadline read or a sleep suspends instead, and its completion resumes the machine.

When the read's bytes arrive, the code after that `await` runs — the write — and `recurse` ends the path and re-enters state 0 with the current values of the parameters ([Async:37–38](../../LeanIn/Async.lean#L37-L38)). The body makes no source-level recursive call: `recurse` transitions through `step` back to state 0.

The hand-written chain above is the same logic resumed through the cell-and-item path. A second representation in the tree, which a compiled body does not run on, is the `VM`, a monad whose socket effects are constructors — `recvE`, `sendE`, `closeE` — interpreted by `runK`, with each socket effect resumed by the raw operations ([VM:8–30](../../LeanIn/Runtime/VM.lean#L8-L30), [151–180](../../LeanIn/Runtime/VM.lean#L151-L180), [192–233](../../LeanIn/Runtime/VM.lean#L192-L233)). The echo written that way stays ordinary `do`:

```lean
partial def vmEcho (c : Runtime.Conn) : Runtime.VM Unit := do
  match ← Runtime.VM.recv c with
  | some bs => Runtime.VM.send c bs; vmEcho c
  | none    => Runtime.VM.close c
```

The `VM` is a separate representation, not the engine a compiled body runs on; it appears below as a distinct historical benchmark form ([async-vm:35](../async-vm.md#L35-L35), [41](../async-vm.md#L41-L41), [65–71](../async-vm.md#L65-L71)). A compiled body can still await one with `await (VM.runAsync m)`, at the cost of that interpreter step ([VM:419–431](../../LeanIn/Runtime/VM.lean#L419-L431), [async-guide:264](../async-guide.md#L264-L264)).

## What the compiler emits

A `Completion α` is a pair of callbacks: `done : α → IO Unit` reports the result, and `fail : IO.Error → IO Unit` reports a failure ([Machine:30–34](../../LeanIn/Async/Machine.lean#L30-L34)). A `RawCell α` is a one-slot, first-wins result cell whose waiters are callbacks run directly on the resolving thread ([VM:80–84](../../LeanIn/Runtime/VM.lean#L80-L84), [94–115](../../LeanIn/Runtime/VM.lean#L94-L115)). Compiling the echo yields four declarations and one inductive. A scratch module containing only that declaration, compiled on this tree, prints:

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

State 0 is where the body starts. Its one field, `Async.Completion Unit`, carries the callbacks that report the machine's end. It submits the read, and the read's resume jumps to state 1 carrying the bytes that arrived. State 1 submits the write, and the write's completion jumps back to state 0. The fields come from a liveness analysis over the body: a variable bound before a suspension and used after it becomes a field, and one that is dead at the suspension is dropped ([Async:20–22](../../LeanIn/Async.lean#L20-L22), [966–988](../../LeanIn/Async.lean#L966-L988)).

Two parts of the shape are worth naming. The connection is not a field: it is the first argument of `step` and `run`, passed along on each jump, and the compiler refuses to make it a state field ([Async:263](../../LeanIn/Async.lean#L263-L263), [551](../../LeanIn/Async.lean#L551-L551), [563–570](../../LeanIn/Async.lean#L563-L570)). The completion is a field in every state, including state 0, so a body that loops forever simply keeps it unused; `return` and `throw` are what call it ([Async:1002–1010](../../LeanIn/Async.lean#L1002-L1010), [800–810](../../LeanIn/Async.lean#L800-L810)). And `step` itself is an ordinary `IO` function — the state is passed in and a resume callback calls `step` again — which is why a suspension needs no cell (where that callback runs is the subject of "Where a continuation resumes" below) ([Async:1030–1035](../../LeanIn/Async.lean#L1030-L1035), [610–617](../../LeanIn/Async.lean#L610-L617)).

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

The generated `run` takes the connection, the authored parameters and the completion; the public `name` wraps it as a `Task.EAsync IO.Error T` whose step builds a completion from the caller's continuation; `spawn` allocates a `RawCell`, pushes the machine's first step through the given push, and returns the cell ([Async:1037–1045](../../LeanIn/Async.lean#L1037-L1045), [1050–1068](../../LeanIn/Async.lean#L1050-L1068)). `run`, `spawn`, `step` and the state type `name.St` are public surface; the constructors and fields are internal, and no layout is promised from one release to the next ([async-guide:75](../async-guide.md#L75-L75), [99](../async-guide.md#L99-L99)). Code that calls `run` or `spawn`, or awaits a machine, never names a constructor.

The `RawCell` returned by `spawn` is the raw counterpart of the `Join` cell from [01 — Mental model](01-mental-model.md). Unlike a task handle, its waiters are callbacks run directly by the resolving thread; task-handle waiters are delivered as executor items ([VM:80–84](../../LeanIn/Runtime/VM.lean#L80-L84), [94–115](../../LeanIn/Runtime/VM.lean#L94-L115), [Task/Basic:1183–1184](../../LeanIn/Task/Basic.lean#L1183-L1184)).

## Writing a body

Every declaration has the same shape: one carried parameter, then the threaded ones, then a result type. In `async def amEcho (c : LeanIn.Runtime.Conn) : Unit := do`, the first parameter is the value the machine is about — a connection for a connection loop, a listener for an accept loop — and its type is the type `step` and `run` take. Each later parameter is threaded: it is a field of state 0 and of every later state that needs it, and `recurse` passes its current value back to state 0. A parameter the body never rebinds keeps its value across iterations; one it rebinds advances ([Async:18–25](../../LeanIn/Async.lean#L18-L25), [async-guide:19–20](../async-guide.md#L19-L20)). `amDelayed`, below, has one carried connection and two threaded parameters: `c` is the carried connection, while `clock` and `d` are threaded through every state so they can be passed back to state 0 through `recurse` ([Async:18–25](../../LeanIn/Async.lean#L18-L25), [966–988](../../LeanIn/Async.lean#L966-L988)). A body can instead take `LeanIn.Async.Op.Interface` as its carried type: an interface containing read, send, send-all and close operations, so the same machine can name those effects without taking a concrete `Conn` ([Op:11–29](../../LeanIn/Async/Op.lean#L11-L29), [Machine:39](../../LeanIn/Async/Machine.lean#L39-L39)).

Inside the body, a `let` without an `await` is inlined into the current state, a bare statement is an action sequenced with `>>=`, and `if`, `match`, `while`, `for`, `break` and `continue` become transitions between states ([Async:27–37](../../LeanIn/Async.lean#L27-L37), [818–830](../../LeanIn/Async.lean#L818-L830), [862–887](../../LeanIn/Async.lean#L862-L887)).

A binding from a classified effect — one of the fixed list of awaited forms in "What you can await" below — takes that effect's result type: bytes for a read, `Except IO.Error Unit` for a write. So most bindings need no annotation. If a live state field's type cannot be inferred from the effect or its uses, compilation reports the field and asks for an ascription (`async: cannot determine the type of state field …`); `let first : ByteArray := await (amChunk.run c)` shows the form ([Async:544–549](../../LeanIn/Async.lean#L544-L549), [558–561](../../LeanIn/Async.lean#L558-L561), [576–584](../../LeanIn/Async.lean#L576-L584)). An ascription is checked against the bound value, not merely recorded ([Async:586–595](../../LeanIn/Async.lean#L586-L595)).

A loop is a small graph of states. `while` compiles to a head state that tests the condition and an exit state that holds the code after the loop; the body jumps back to the head, `break` jumps to the exit, and `continue` jumps to the head, which is why both must end their path ([Async:885–906](../../LeanIn/Async.lean#L885-L906), [925–934](../../LeanIn/Async.lean#L925-L934)). The counter in this machine is a field: it is bound before a suspension and read after it, so each iteration's state carries its current value.

```lean
async def amLoop (c : LeanIn.Runtime.Conn) : Unit := do
  let i : Nat := 0
  while i < 3 do
    await (LeanIn.Runtime.Io.sendAllRaw c #[s!"msg{i}\n".toUTF8])
    let i := i + 1
  await (LeanIn.Runtime.Io.closeRaw c)
```

When the code after an `if` or `match` suspends again, it is compiled once into a shared state both arms jump to; a tail that does not suspend is inlined into each arm instead ([Async:862–884](../../LeanIn/Async.lean#L862-L884), [954–962](../../LeanIn/Async.lean#L954-L962)).

Every path ends in one of a few ways: `recurse` for another round, `return e` for the result, `throw e` for the error, `halt` to stop the machine, or `break`/`continue` inside a loop. A close is different: it is a tail effect, the last effect on a path, and only pure statements or a completion may follow ([Async:767–791](../../LeanIn/Async.lean#L767-L791), [833–844](../../LeanIn/Async.lean#L833-L844)). A bound close hands its `Bool` to that pure tail, which may branch on the result before the path finishes; `amDelayed` uses it to return or throw ([Async:37–40](../../LeanIn/Async.lean#L37-L40), [833–844](../../LeanIn/Async.lean#L833-L844)). An unbound close is made loud: the generated code throws if the loop refused the submission ([Async:833–844](../../LeanIn/Async.lean#L833-L844)). A path that simply runs out is rejected — `async: a path does not end in recurse, a close, or halt` — and so is a `return` or `throw` with items after it ([Async:796–816](../../LeanIn/Async.lean#L796-L816)).

A machine can wait on a clock it is given. The read in `amDelayed` is untimed; its ordinary `clock` parameter supplies only the following `sleepRaw`, so a virtual clock can advance that wait ([Clock:14–23](../../LeanIn/Runtime/Clock.lean#L14-L23), [Io:4276–4283](../../LeanIn/Runtime/Io.lean#L4276-L4283)). This one-shot machine reads, sleeps on the injected clock, writes, and closes:

```lean
async def amDelayed (c : LeanIn.Runtime.Conn) (clock : LeanIn.Runtime.Clock)
    (d : Std.Time.Millisecond.Offset) : Unit := do
  let bs := await (LeanIn.Runtime.Io.recvRaw c 65536)
  await (LeanIn.Runtime.Io.sleepRaw clock.schedule d)
  await (LeanIn.Runtime.Io.sendAllRaw c #[bs])
  let closed := await (LeanIn.Runtime.Io.closeRaw c)
  if closed then return () else throw (IO.userError "amDelayed: the loop refused the close")
```

`amStall`, in the same module, races the read instead: `recvTimeoutRaw` resumes with `none` for a stalled read, `some (.ok none)` for end of stream, `some (.ok (some bytes))` for data, and `some (.error e)` for a transport failure, and the body decides which of those closes and which raises ([Machines:32–50](../../LeanIn/Test/Machines.lean#L32-L50), [Io:4303–4335](../../LeanIn/Runtime/Io.lean#L4303-L4335)).

## What you can await

The classifier accepts a closed set of syntax forms. It knows the built-in socket, timer, cell, machine and interface cases; `awaitOp` takes its result type from the selected `Awaitable`, so a bound value live across a suspension needs an ascription ([Async:342–370](../../LeanIn/Async.lean#L342-L370), [374–421](../../LeanIn/Async.lean#L374-L421), [544–561](../../LeanIn/Async.lean#L544-L561), [576–595](../../LeanIn/Async.lean#L576-L595)). The everyday forms are the socket and timer operations:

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
| `Foo.spawn push c …`                                                             | `RawCell (Except IO.Error T)`    |
| `RawCell.new`, `RawCell.await h`, `RawCell.resolve cell v`                       | `RawCell α`, `α`, `Unit`         |
| `Runtime.selectRaw h0 h1` ([VM:127–138](../../LeanIn/Runtime/VM.lean#L127-L138)) | `Nat × α`                        |
| `VM.runAsync m`                                                                  | the interpreted machine's result |
| `Op.read`/`send`/`sendAll`/`close` on an `Op.Interface`                          | the interface's result types     |
| `Machine.awaitOp push op`                                                        | the selected `Awaitable` result  |

Anything else in `await` position is rejected with `async: unsupported effect in await` ([Async:856](../../LeanIn/Async.lean#L856-L856)). Two extensions are part of the surface: `awaitOp`, which hands a pending computation to a backend-selected `Awaitable` instance, and another compiled machine, through its generated `run` or `spawn` ([Machine:46–63](../../LeanIn/Async/Machine.lean#L46-L63), [async-guide:264](../async-guide.md#L264-L264)). A machine call is checked by provenance, not by shape: the generator tags the `run` and `spawn` it writes, and a hand-written function named `run` is refused even when a matching state type exists, because accepting anything shaped like `run` would let a function with no completion contract suspend the machine ([async-guide:83](../async-guide.md#L83-L83), [Async:381–398](../../LeanIn/Async.lean#L381-L398), [408–421](../../LeanIn/Async.lean#L408-L421), [1070–1072](../../LeanIn/Async.lean#L1070-L1072)).

## Machines calling machines

A machine calls another by awaiting its `run`. The classifier fills the callee's last parameter — the completion — with the caller's continuation: the callee's `done` is the caller's next state, and its `fail` is the caller's failure channel. No cell and no delivery item sit between them, so the callee's completion runs the caller's continuation directly ([Async:653–662](../../LeanIn/Async.lean#L653-L662), [async-guide:63](../async-guide.md#L63-L63)). `amParent` reads two answers by calling the `amChunk` defined above twice:

```lean
async def amParent (c : LeanIn.Runtime.Conn) : Unit := do
  let first : ByteArray := await (amChunk.run c)
  let second : ByteArray := await (amChunk.run c)
  await (LeanIn.Runtime.Io.sendAllRaw c #[first, second])
  recurse
```

A spawn is the other composition: it lets the parent submit two child computations before awaiting either result. `Foo.spawn push c …` allocates a `RawCell`, pushes the machine's first step through `push`, and returns the cell without waiting for the child; `await (RawCell.await h)` is the join ([Async:1050–1068](../../LeanIn/Async.lean#L1050-L1068), [664–677](../../LeanIn/Async.lean#L664-L677)). Here each child sleeps on the clock and returns a payload, and the parent spawns two of them before it joins either:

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

`selectRaw` races two cells of one type: the first to resolve resumes the waiter with its index and value, and the other's resolution is ignored — the selector does not cancel the other producer ([VM:119–138](../../LeanIn/Runtime/VM.lean#L119-L138)). The guide's timer example is a case where the loser's timer still fires ([async-guide:196](../async-guide.md#L196-L196)); the code does not promise more than that for an arbitrary producer, and a producer that must stop needs its own cancellation, which [05 — Cancellation](05-cancellation.md) covers.

## Results, failure, and running it

A declaration's result type is what `return` delivers and what an uncaught `throw` reports as `.error`. The public `name` is a `Task.EAsync IO.Error T`, so a caller gets `Except IO.Error T`; a body that ends in `recurse` or `halt` may never call its completion at all, which is the right shape for a connection loop started for its side effects and never awaited ([Async:1042–1045](../../LeanIn/Async.lean#L1042-L1045), [800–810](../../LeanIn/Async.lean#L800-L810), [async-guide:99](../async-guide.md#L99-L99)). There is no `try` in this compiled subset: a `throw` ends the path and arrives as `.error` on the public computation and on the awaiting machine's failure channel ([async-guide:268](../async-guide.md#L268-L268)).

There are three ways to start one. `Runtime.run e (name args)` drives the public computation on an executor and returns its `Except` ([Runtime/Basic:807–811](../../LeanIn/Runtime/Basic.lean#L807-L811)). `name.run c completion` runs the machine from state 0 on the calling step and hands you the terminal callbacks. `name.spawn push …` passes its first step to the supplied push function and gives you the `RawCell` ([Async:1050–1068](../../LeanIn/Async.lean#L1050-L1068)). `DefuncEcho` uses the second: the accept loop starts one machine per connection with a completion that reports a failure and otherwise does nothing ([DefuncEcho:127–134](../../LeanIn/Exe/DefuncEcho.lean#L127-L134)).

```lean
def detached : LeanIn.Async.Completion Unit :=
  { done := fun _ => pure (), fail := fun e => IO.eprintln s!"defuncEcho: {e}" }
```

Inside a compiled body, a machine is awaited through `run`; awaiting the public `name` is not a classified effect ([async-guide:267](../async-guide.md#L267-L267)).

A failure has exactly one cleanup owner, which keeps a connection from being closed twice or left open. A completion the loop reports as failed is closed by the loop, which raises if the shim refuses the close; a submission the loop refuses immediately is closed by the primitive that made it, because no completion will ever arrive; an end of stream is closed by the machine, which also raises on a refused close ([async-guide:237–245](../async-guide.md#L237-L245), [Io:2099–2112](../../LeanIn/Runtime/Io.lean#L2099-L2112), [4118–4125](../../LeanIn/Runtime/Io.lean#L4118-L4125), [4292–4301](../../LeanIn/Runtime/Io.lean#L4292-L4301)). The generated read arm follows that split: its end-of-stream branch closes, and its error branch does nothing because the loop has already closed ([Async:600–617](../../LeanIn/Async.lean#L600-L617)).

## Where a continuation resumes

A raw operation takes a callback and calls it with the result; there is no cell to resolve ([Io:4126–4128](../../LeanIn/Runtime/Io.lean#L4126-L4128), [4155](../../LeanIn/Runtime/Io.lean#L4155)). Where that callback runs depends on the connection. With a delivery route installed, the raw completion is wrapped in an executor item and pushed through it, so it runs as a step on a carrier; with none, it runs inline on the loop thread that completed the operation ([Io:711–712](../../LeanIn/Runtime/Io.lean#L711-L712), [727–729,751–755](../../LeanIn/Runtime/Io.lean#L727-L729), [4257–4264](../../LeanIn/Runtime/Io.lean#L4257-L4264)). The group listener's serving wrapper installs such a route before the body's first step; the plain accept operations do not ([Io:3978–3982](../../LeanIn/Runtime/Io.lean#L3978-L3982), [4014–4018](../../LeanIn/Runtime/Io.lean#L4014-L4018), [774–782](../../LeanIn/Runtime/Io.lean#L774-L782), [Net:2092](../../LeanIn/Runtime/Net.lean#L2092)).

`DefuncEcho` is the no-route example. Its accept loop uses `Runtime.Listener.accept`, whose plain accept path does not install a delivery route ([DefuncEcho:130–134](../../LeanIn/Exe/DefuncEcho.lean#L130-L134), [Net:49–55](../../LeanIn/Runtime/Net.lean#L49-L55), [Io:3978–3982](../../LeanIn/Runtime/Io.lean#L3978-L3982)). In this single-carrier example, the accept loop, the connection's effects and the raw resumes run on the driver thread ([async-guide:270](../async-guide.md#L270-L270)). The thread-ID check records, in this tested scenario, each child's completion thread equal to its parent's resume thread, with both equal to the driver's ([executor-contract:4263–4269](../../tests/executor-contract.sh#L4263-L4269)). This loop-thread behaviour belongs to a connection with no delivery route installed, not to raw delivery as such.

## What the measurements show

The measurements that motivated the work were taken in stages, on the server that has since been removed ([async-vm:3](../async-vm.md#L3-L3)). Each row measures the delivery mechanism or the `VM` interpreter; none of them measures a machine the `async` compiler emitted. Here `C` is the number of connections and `p50` is median latency; an instructions/request figure is the instruction-count profile for one request.

| what was measured                     | construction                                                                                           | result                                                                                                                                               |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| raw delivery against the chained echo | plain TCP echo, comparing the continuation-passing echo with raw delivery                              | 67.4k → 29.7k instructions/request (−56%); C=32 throughput +27% ([async-vm:35](../async-vm.md#L35-L35))                                              |
| the echo in the `VM` monad            | the same echo written as `do` in `VM`                                                                  | 30.9k instructions/request, within about 6% of the hand-written raw echo; C=32 +22% over the chained echo ([async-vm:41](../async-vm.md#L41-L41))    |
| the connection loop in the `VM`       | the removed HTTP/1.1 server's `serveConn` connection loop against its `VM` form, on the HTTP benchmark | 200,794 → 106,749 instructions/request (−47%); C=32 25,210 → 44,140 req/s (+75%); C=32 p50 1,223 → 658 µs ([async-vm:65–71](../async-vm.md#L65-L71)) |

Read them for what they are. The first two rows compare delivery mechanisms on an echo with two suspensions and no request protocol; the third includes the removed server's request layer, which is why its percentage is smaller ([async-vm:81](../async-vm.md#L81-L81)). The compiler was validated at the time for correctness — the echo first, keep-alive, then that server's actual connection drive — but no row measures a machine the compiler emitted, so the instruction counts say what the mechanism and the interpreter cost, not what a compiled body costs ([async-vm:49](../async-vm.md#L49-L49)). The historical page offers a rough attribution of the −47%: about 23 points from removing the stall timeout and about 30 from the delivery VM, with the no-timeout spike at ~154k → 107k instructions/request ([async-vm:73](../async-vm.md#L73-L73)). The historical page labels these results experiment-quality, and the HTTP server used for the connection-drive measurement has since been removed ([async-vm:3](../async-vm.md#L3-L3), [84](../async-vm.md#L84-L84)).

## When to use it

Write an `async def` when the body is a connection, request or handler loop over the classified effects; that is the shape the compiler is designed for, and the examples in this chapter are the shapes such a loop takes ([Async:16–25](../../LeanIn/Async.lean#L16-L25)). Use the runtime `Async` when you need an effect outside the set: `Async.ofIO` lifts an `IO` action, but it runs the action inline, so a blocking action blocks the carrier that fires the step ([Task/Basic:1288–1291](../../LeanIn/Task/Basic.lean#L1288-L1291)). A dynamic effect can stay inside a compiled body through `await (VM.runAsync m)`, at the cost of that interpreter step ([async-guide:264](../async-guide.md#L264-L264), [VM:419–431](../../LeanIn/Runtime/VM.lean#L419-L431)).

The limits are the ones stated above, collected: the effect set is closed; the state layout and constructor names are internal and not promised; the implementation is experiment-quality — the historical page marks the `VM`, the raw delivery path and the `DefuncEcho` example that way, validated at the time on an echo and on the actual connection drive of the HTTP server since removed, so read them as a working engine, not a hardened one; the loop-thread behaviour of a raw resume holds only where no delivery route is installed; and the `VM` interpreter runs its client on the loop thread, which suits the single-carrier driver and needs thought for more than one carrier ([async-guide:264](../async-guide.md#L264-L264), [75](../async-guide.md#L75-L75), [async-vm:3](../async-vm.md#L3-L3), [49](../async-vm.md#L49-L49), [83–84](../async-vm.md#L83-L84), [Io:4126–4128](../../LeanIn/Runtime/Io.lean#L4126-L4128)).

[08 — Service](08-service.md) shows `Handler.machine` taking a service `Runner`: the shell calls it with the executor push, an accepted request and a `Completion`, and its body calls the generated `run` with the request's `Conn` and that completion ([Service:588–589](../../LeanIn/Async/Service.lean#L588-L589), [609–613](../../LeanIn/Async/Service.lean#L609-L613)).

### From the systems side

Read a compiled machine as a coroutine lowered to a tagged state: `step` switches on the tag, and `run` starts it at state 0. A raw I/O callback resumes the generated continuation, which calls `step` with the saved state; a connection route can enqueue that callback as an executor item, while a connection without one runs it inline on the loop thread ([Async:1016–1045](../../LeanIn/Async.lean#L1016-L1045), [Io:711–712](../../LeanIn/Runtime/Io.lean#L711-L712), [727–729,751–755](../../LeanIn/Runtime/Io.lean#L727-L729)). The saved frame is a constructor carrying the live values, and a machine-to-machine call passes the caller's continuation as the callee's completion, so composing two machines allocates no cell ([Async:653–662](../../LeanIn/Async.lean#L653-L662)).

### From the Lean side

`name.St` is an inductive, `name.step` a `partial def` taking the connection and a state and returning `IO Unit`, `name.run` a function ending in a `Completion`, and the public `name` an `EAsync`. The compiler is a command elaborator that emits these declarations and tags the `run` and `spawn` it writes for the provenance check ([Async:996–1068](../../LeanIn/Async.lean#L996-L1068), [1070–1072](../../LeanIn/Async.lean#L1070-L1072)).

## References

- [06 — I/O and timers](06-io-and-timers.md): the loop, the clocks and the completion path a machine resumes through.
- [`docs/async-guide.md`](../async-guide.md): the compiled surface and the stated limits.
- [`docs/async-vm.md`](../async-vm.md): the defunctionalization record and the measurements.
- [`LeanIn/Async.lean`](../../LeanIn/Async.lean): the compiler and the declarations it generates.
