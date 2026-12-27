module

public meta import Lean
public meta import Lean.Parser.Term
public import Lean.Data.Options
public meta import LeanIn.Async.Attr
public import LeanIn.Async.Op
public import LeanIn.Async.Machine
public import LeanIn.Task.Basic
public import LeanIn.Runtime.Net
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.VM


public section
/-!
# `async` — split-at-`await`, liveness-driven state machines, with control flow

`async def name (c : Conn) (x : T) … : R := do …` (with an optional `raises E` clause after the result type) compiles a connection-loop body into a per-function state machine. An optional doc comment followed by an optional `private` or `public` visibility modifier may precede `async def`, applying to the authored declaration and every generated declaration (`name.St`, `name.step`, `name.run`, the internal `name.runWithAbort`, the internal `name.spawnWithAbort`, the internal `name.spawnAwaitWithAbort`, the entry `name`, `name.spawn`, `name.spawnAwait`), while an unmodified declaration keeps the ambient module/`public section` visibility.
The body is lowered **recursively**: pure code is inlined into the current state's step, each `await`
suspends the current state, and `if`/`match`/`while`/`recurse` become transitions between states. A **liveness
analysis** decides which variables each state carries as fields (those bound before and used after a
suspension). The first parameter `(c : Conn)` is the connection — a constant step parameter; **every further
parameter is a threaded field**: state 0 carries it, and `recurse` passes its current value back to state 0, so
a value the body never rebinds (a config, a handler, a clock) keeps its value across iterations, and one the
body rebinds (a protocol machine) advances — there is no split to get silently wrong. Every generated state
runner (`step`, the private raw-specialized helpers, `runWithAbort`, `spawnWithAbort`,
`spawnAwaitWithAbort`, and the kept callback/finalizer families) also takes a hidden fixed
`__asyncLocal : LeanIn.Task.Local` immediately after the connection; it is not a state field and is never
copied through `St`. The public entry `name` seeds it from `ctx.«local»`, while public `run`/`spawn`/`spawnAwait`
keep their signatures and seed it empty; compiled calls pass the caller's `__asyncLocal`.

Grammar:
- `let x := await (e)` / `await (e)` — a suspension.
- `let x := e` / `let x : T := e` — pure code, inlined (an ascription is what pins a state field's type;
  destructuring `let (a, b) := e` is not supported — bind components separately).
- a bare `e` — an action, sequenced with `>>=` exactly as `do` would (a term-level `let _ :=` would bind the
  action as a value and never run it).
- `if c then A else B` (the `else` is optional), `match s with …` — control flow; each branch is a nested
  body. A control-flow item in the middle of a sequence hoists the rest into a *shared* continuation state, so
  converging paths are compiled once.
- `while c do B` (desugared through the same transitions), `for x in xs do B`, `break`, `continue`.
- `try B catch e => H` / `try B catch _ => H` — the body compiles with its fail routing redirected to the
  handler's entry state; `e` has the machine family's raise type `ε` (`IO.Error` when the declaration omits
  `raises`), a `throw` in the handler re-raises to the enclosing fail channel, nested `try`s shadow within
  their body, and a `throw` in a `close` tail remains terminal — an enclosing `try` never sees it; a `try` inside
  a close tail is refused.
- `recurse` — jump back to state 0 (must end a path). A close ends a path too; only pure statements may
  follow it, and they run after the socket goes (a completion signal is the use). `halt` ends a path as a
  return — the machine stops; a result-bearing machine delivers its `CompletionOf.done` (or `fail` for a
  `throw`, in the machine family's raise type) and then halts.
- `callback <name> : <R> := do B` — a completion-callback declaration, a top-level item of an `async def`
  body (never inside control flow or another callback), invoked in await position as
  `await (callback <name>)` from the enclosing body or acyclically from another declared callback; a
  cycle among declared callbacks is refused. The callback has no `raises` clause: it shares the
  enclosing declaration's raise type `ε`, and a callback body that awaits a machine of another raise
  family is refused. Computed inlining sees the callback-declaration graph first: an unexported callback
  with exactly one syntactic invocation site, no `recurse`/`halt`, and a compiled state count within
  active `LeanIn.Async.mergeBound` (`0` = no bound) inlines into its caller's machine family and emits
  no separate callback family. Exported callbacks (kept as roots), multi-use callbacks, unsafe
  terminators (`recurse`/`halt`), over-bound callbacks and opt-out
  `LeanIn.Async.computedInlining false` keep their own machine family
  `<parent>.<name>.St`, `<parent>.<name>.step`, `<parent>.<name>.run` with the captured enclosing
  authored parameters in state 0 and direct `R → IO Unit` / `ε → IO Unit` continuations in place of a
  `CompletionOf` cell; the invocation calls `<parent>.<name>.run` directly with the connection, the
  caller's `__asyncLocal`, the current values of its captures, the done and fail continuations, and the
  enclosing `__asyncAbort`. Kept callbacks are emitted in dependency order.
- `finally do B` — a finalizer declaration, a top-level item of an `async def` body (at most one; never
  inside control flow, a callback or another finalizer), declaring the finalizer for the whole enclosing
  body. It captures only the carried connection and used authored parameters in authored order, shares
  the enclosing declaration's raise type, and cannot invoke enclosing callbacks. It compiles to a kept
  family `<parent>.finally.St`/`.step`/`.run` with the hidden `__asyncLocal : LeanIn.Task.Local` after the
  connection and direct continuations `Unit → IO Unit`, `ε → IO Unit` and `AbortDestination`, emitted
  before the enclosing declarations. When present, `runWithAbort` wraps
  the body's done/fail/abort through `finallyDirect`, so `run`, `spawnWithAbort`, `spawnAwaitWithAbort`
  and machine-call awaits all run the finalizer before delivering or aborting, and the entry `name`
  registers counted cleanup through `finallyEntry` (shared route) or `finallyEntryPinned` (`PinnedConn`
  owner lane). A finalizer typed failure wins over the body value and a body typed failure; a finalizer
  abort goes to the abort destination; declarations without `finally` emit the unchanged family shape.

Finalizer cancellation is per entry: cancelling an enclosing task runs the enclosing machine entry's counted
cleanup and does not, by itself, cancel a nested machine-call callee, whose own finalizer runs on its
completion, fail or abort through its `runWithAbort` wrapper; a caller that needs a nested callee cancelled
uses scopes or explicit cancellation.

Every generated state threads the internal completion field `__asyncDone : CompletionOf ε R` and the
internal abort destination `__asyncAbort : LeanIn.Async.AbortDestination` beside the authored parameters.
The hidden `__asyncLocal` parameter stays outside the state: the generated internal runners and kept
callback/finalizer families carry it immediately after the connection, seeding the entry from `ctx.«local»`,
public `run`/`spawn`/`spawnAwait` from `{}`, and a compiled machine call/spawn/spawn-await/collapse/callback from
the caller's `__asyncLocal`. A compiled op-route await lowers to
`Machine.awaitOp (Machine.ContextRoute.mk __asyncLocal push) op …` (or the pinned route's local-first
`awaitOp`), so the awaited operation observes that local. The abort destination is distinct from the typed
`fail` channel and is never mapped
into `ε`; the public `run` seeds it with `AbortDestination.unscoped`, while a direct machine-call await invokes
the callee's generated internal `runWithAbort` with the caller's `__asyncLocal` and `__asyncAbort`, and a
compiled `spawn`/`spawnAwait` call invokes the generated internal `spawnWithAbort`/`spawnAwaitWithAbort` with
the caller's `__asyncLocal` and `__asyncAbort` (the public `spawn`/`spawnAwait` keep their signatures and seed
the empty local and `AbortDestination.unscoped` for direct callers). A transport failure delivered by an awaited
`LeanIn.Async.Op.read`/`Op.send`/`Op.sendAll` operation (`some (.error e)` for `read`, `.error e` for
`send`/`sendAll`) invokes the state's `__asyncAbort` directly, bypassing every typed catch handler and
`CompletionOf.fail`; a successful or stalled result continues through the generated continuation with the
source's result value. A callback-style `.runMachine` call keeps its plain continuation argument because
a tagged generated `run` ends in `CompletionOf`.

Computed inlining sees the callback-declaration graph first: an unexported callback with exactly one
syntactic invocation site, no `recurse`/`halt`, and a compiled state count within active
`LeanIn.Async.mergeBound` (`0` = no bound) inlines into the caller's `St`/`step` and emits no separate
callback family; its captures stay caller scope values, its states merge into the caller, and its
returns, throws and transport aborts route through the caller's continuations and `__asyncAbort`.
Exported callbacks (kept as roots), multi-use callbacks, unsafe terminators (`recurse`/`halt`),
over-bound callbacks and opt-out `LeanIn.Async.computedInlining false` keep their own callback
families. A kept callback compiles to a separate family `<parent>.<name>.St`/`.step`/`.run` whose
visibility follows the enclosing declaration; its constructors and fields are internal layout. Kept
callbacks are emitted in dependency order, and a callback body may invoke another declared callback
acyclically via `await (callback <name>)`. State 0 of a kept family carries the captured enclosing
  authored parameters in authored order (the carried connection stays the step parameter and the hidden
  `__asyncLocal : LeanIn.Task.Local` follows it; unused parameters are dropped), then the direct
  continuations `__asyncDone : R → IO Unit`, `__asyncFail : ε → IO Unit` and
  `__asyncAbort : LeanIn.Async.AbortDestination`. No `CompletionOf`
value is constructed at the callback's entry or its call site, and a kept family has no `name` entry,
`spawn`, `spawnAwait` or `runWithAbort`. Capture is limited to the enclosing declaration's authored
parameters (a local binding is refused), and each callback's captures are closed over the callbacks it
invokes and the type dependencies of its captured parameters. `return` applies the call-site
continuation (or `__asyncDone` for a kept callback) and `throw` routes through the enclosing `try`
handler or fail route (`__asyncFail` for a kept callback). Named diagnostics refuse a nested or
duplicate callback, an unknown invocation, invocation arguments, an enclosing-local capture, a
callback cycle, and a callback body that awaits a machine of a different raise family; a wrong-typed
`throw` is rejected against `__asyncFail : ε → IO Unit`.

Effects this cut resumes: `Io.recvRaw` (the byte payload continues on `.ok (some …)`; an end of stream or a
failure closes), `Io.recvTimeoutRaw` (the full race outcome is delivered: `none` stalled, `some (.ok …)` read,
`some (.error …)` failed), `Io.sendAllRaw`/`Io.sendRaw` (the `Except` is delivered to a bound result; an
unbound result discards it and the continuation still runs), `Io.closeRaw`, `VM.runAsync` (a sub-computation's result is delivered to the
bind), and **machine calls**: any `*.run` application suspends on the callee, whose `run` must declare its
 completion last — a `CompletionOf ε` the callee invokes with its result or failure; the generator fills that
slot with the caller's continuation, so a machine awaiting a machine is a raw resume and **no cell**, exactly
as any hand-written completion slot works. A machine-call await shares the caller's raise type `ε` (one raise
type per machine family), so the callee's fail slot flows into the caller's completion without re-encoding;
a callee whose family declares a different raise type is refused at the await. A machine declaring
`raises E` sets its family's `ε` to `E` and its entry `name` to `Task.EAsync E R`; omitting the clause keeps
`ε = IO.Error`. An awaited `LeanIn.Task.Sync.Channel.recv`/`send`, `LeanIn.Task.Sync.Mutex.lock` or
`LeanIn.Task.Sync.Semaphore.acquire` spelled as the op operand of either `awaitOp` form — qualified or
with the namespace open — is recognized through the existing generic operand path (no new classifier
pattern or effect-naming group): a send binds `SendResult`, a receive binds `RecvResult α` when its
channel operand is a threaded parameter whose declared type is `LeanIn.Task.Sync.Channel α` (the type
head resolved against the environment; otherwise the result type stays unknown and only an ascription
pins it), and a mutex lock or semaphore acquire binds `Unit`. Such an await binds its push and operand
terms once and attempts the public synchronous ready operation in-step (`Channel.trySend`/`tryRecv`,
`Mutex.tryLock`, `Semaphore.tryAcquire`): a ready outcome (`sent`/`value`/`closed`, `closed`, or `true`)
continues directly with the typed result and no suspension registration, while `full`/`empty`/`false`
falls back to the existing blocking wrapper (`Channel.send`/`recv`, `Mutex.lock`, `Semaphore.acquire`)
through `Machine.awaitOp (Machine.ContextRoute.mk __asyncLocal push)` or, in a pinned body, the local-first
`(LeanIn.Runtime.PinnedConn.route c).awaitOp`. A pinned
body's ready branch continues inline on its current owner-lane step. An awaited `LeanIn.Runtime.select`
`arm arms` spelled as the op operand of either `awaitOp` form is recognized through the same existing
generic operand path (no new top-level classifier pattern or effect-naming group): it binds its push, arm
and arms terms once, scans `arm :: arms` in list order with the public `Task.Join.value?` over the `.cell`
arms, continues directly with the first ready cell's mapped value, and skips `.timer` arms because a timer
becomes ready only through its executor-delivered fire (an earlier timer therefore does not beat an
already-resolved later cell); `.submitted` and `.deadline` arms are also skipped by the synchronous scan
and handled by the fallback. When no cell arm is ready it falls back to the existing
`Runtime.select` wrapper on the same bound locals through `Machine.awaitOp (Machine.ContextRoute.mk
__asyncLocal push)` or, in a pinned body, the local-first `(LeanIn.Runtime.PinnedConn.route c).awaitOp`; the
ready scan registers, withdraws and claims nothing,
while the fallback preserves first-completion claim, loser withdrawal, producer retention, cancellation,
timer retirement, deadline retirement and owner-lane commit. Limits: `selectRaw` is unchanged (no public `RawCell`
readiness probe is added), standalone timer lowering is not implemented (#220 NO-GO; a timer arm exists
only inside the `Runtime.select` fallback), and timer arms are not synchronously ready-scanned
(submitted/deadline arms likewise). These ready paths add no public declaration, awaitability row, effect verb or generated
declaration name; the existing wrappers stay on every fallback. A spawned machine `Foo.spawn push c args` — recognized by the spawn provenance tag — binds its completion cell at the machine's
result type `LeanIn.Runtime.RawCell (Except ε R)`, where `Except ε R` is read from the spawn declaration's own
`IO (LeanIn.Runtime.RawCell (Except ε R))` type, so the cell crosses suspensions as a typed field
without an ascription; compiled lowering starts the child through the generated internal `spawnWithAbort`
with the caller's `__asyncAbort` and leaves the completion cell unresolved on a child transport abort. An
awaited machine `Foo.spawnAwait push c args` — also generated beside every
machine's `run` and provenance-tagged like the spawn — starts the callee through the executor's inject and
delivers its result to the caller's own continuation (the callee's completion slot *is* the caller's resume;
no cell): a bound result is typed the machine's result `R`, the one-raise-type-per-family boundary
applies exactly as to a machine-call await, and compiled lowering calls the generated internal
`spawnAwaitWithAbort` with the caller's `__asyncAbort` so a child transport abort reaches that inherited
destination directly. A first-class timer `await (LeanIn.Runtime.timerRaw push clock d cancel cell v)`
arms a one-shot timer that resolves `cell` with `v` at the deadline — first-wins, so the timer composes with
`selectRaw` and the shared-cell race as a direct arm, no wrapper machine needed for the timer arm — and binds
the returned retirement action (`IO Unit`; an in-step effect that does not suspend: running it removes the
wheel entry exactly once, whether before or after the fire, and setting the `cancel` token first makes an
already-taken fire inert). A deadline race `await (LeanIn.Runtime.timeoutRaw push clock d body)` bounds a
Tier-1 body — a machine call, a spawn-await, an `awaitOp`/channel/sync/select operation, a `sleepRaw`, or a
`RawCell.await` — against the deadline through one first-wins cell: a body win reads `some v` and retires the
timer's wheel entry eagerly (both arrival orders converge on one fire-or-retire outcome), a deadline win reads `none` while the loser settles via its own path with nothing withdrawn; a bound result is typed `Option α`
with `α` from the body's mapping (`Option (Except ε R)` for a machine call or spawn-await, `Option Unit` for a
sleep, a mutex lock or a semaphore acquire, the op's result type for a channel/sync/select operation, the
cell's element for a join) and an ascription still wins. A Tier-1 timeout body over a channel send/receive,
mutex lock, semaphore acquire or `Runtime.select` uses the same ready/fallback lowering stated above. Bodies whose suspend policy is value-shaping (`recvRaw`, `sendRaw`/`sendAllRaw`, the `Op.*` forms) are
refused with the effect named — stage the suspension's result in a `RawCell` and race it against a `timerRaw`
arm instead, or spawn a runner machine that performs the suspension under its full policy and resolves a
staged cell. A compiled machine whose carried connection parameter's declared type resolves to the public opaque
`LeanIn.Runtime.PinnedConn` is a **pinned-body machine**: its op-route awaits, spawn joins and spawn-awaits
lower through the connection route `(LeanIn.Runtime.PinnedConn.route c)` (`awaitOp`, `commitStart`,
`commitStart2`) instead of the plain `Machine.awaitOp`, `RawCell.await` and `spawnAwaitWithAbort` forms
(a collapsed immediate spawn+join uses `commitStart2` so its both-delivered `Except` value branches commit
to the owner lane, and the explicit `spawnAwait` form uses `commitStart2` for its done/fail continuations). Each
helper registers a closed settlement item under the connection owner's stop capability before starting,
commits the caller's continuation through that registration onto the connection owner lane, and drops a
refused commit so no caller code runs on the completing carrier; internal delivery work, child steps and child
completion callbacks may run on the completing carrier. Non-pinned machines use the plain lowering without
route helpers: ready channel/sync/select continuations run inline on the current step, a not-ready
channel/sync/select falls back through `Machine.awaitOp (Machine.ContextRoute.mk __asyncLocal push)` to the
existing wrapper, an immediate single-use
spawn+join collapses to `spawnAwaitWithAbort` with no completion cell, and every retained spawn+join keeps
`spawnWithAbort` plus `RawCell.await` (resuming inline on the resolving thread).
An awaited `LeanIn.Runtime.RawCell.await h` whose handle `h` is an in-scope typed spawn
cell binds `Except ε R` from that spawn; any other join keeps the ascribe-or-fail path, and awaiting the
machine entry name `Foo c args` remains unclassified. When an awaited `Foo.spawn` into a simple
non-anonymous cell binder is immediately followed in the same item list and try extent by an awaited
`RawCell.await` of that cell, and the cell handle is single-use and non-escaping (its only occurrence is
the join operand and it appears nowhere after the join, including branches, loops, nested binders and type
ascriptions), the pair collapses to the generated internal `spawnAwaitWithAbort` directly: no completion
cell is allocated (`RawCell.new`/`await`/`resolve`, `spawnWithAbort` and a cell state field are absent),
the child's done and typed fail map `.ok v` and `.error e` to the same join continuation typed
`Except ε R` (a child typed failure stays an `.error` value, so a parent typed `try`/`catch` is not entered
unless the parent rethrows or delivers it), the child inherits the caller's `__asyncAbort` (a child
transport abort goes to that destination directly, never `.error`), a spawn-cell ascription is still
checked at elaboration (`rfl` against `RawCell (Except ε R)`), and in a pinned body the settlement is
registered through `commitStart2` so both delivered branches commit onto the owner lane while a refused
commit, stop or late child runs no caller code. Explicit `Foo.spawnAwait` is unchanged; escaping, stored,
multi-use, unbound, anonymous, non-adjacent, control-flow-separated or cross-branch spawn+join, non-spawn
`RawCell.await`, and a join ascription mentioning the cell keep the existing cell, `spawnWithAbort` and
`RawCell.await` lowering. Field types
are inferred
without a general elaboration pass: a threaded parameter keeps its signature
type, an `Io.recvRaw`-bound variable is `ByteArray`, a `recvTimeoutRaw`-bound one is
`Option (Except IO.Error (Option ByteArray))`, a `sendRaw`/`sendAllRaw`-bound one is `Except IO.Error Unit`,
an ascribed binding keeps its type, and any other pure-bound field is read off its use —
`sendAllRaw`/`sendRaw` argument ⇒ `Array ByteArray`, `if`-condition ⇒ `Bool`, argument of a parameter's
arrow ⇒ its domain — and anything else is a **compile error naming the field** and its remedy, never a silent
`Unit` placeholder.
-/

/-- Report the computed inlining analysis graph, node use counts and policy predictions for each `async def`
declaration as deterministic `async-inlining|…` log lines. -/
public meta register_option LeanIn.Async.reportInlining : Bool := {
  defValue := false
  descr := "report the computed inlining analysis graph and policy predictions for each async def" }

/-- Inline eligible unexported single-use completion callbacks into their caller's state machine. -/
public meta register_option LeanIn.Async.computedInlining : Bool := {
  defValue := true
  descr := "compile eligible unexported single-use completion callbacks into their caller" }

/-- Maximum callback state count eligible for inlining; `0` applies no bound. -/
public meta register_option LeanIn.Async.mergeBound : Nat := {
  defValue := 0
  descr := "maximum callback state count eligible for inlining (0 applies no bound)" }

/-- Drop threaded captures that are dead in a state from that state's fields for a family whose body
contains no `recurse`; a family with a `recurse` keeps every threaded field in every state. -/
public meta register_option LeanIn.Async.pruneDeadCaptures : Bool := {
  defValue := false
  descr := "drop dead threaded captures from states of a family without recurse" }

namespace LeanIn.Async

/-- **Suspend a compiled machine on a pending computation.** `push` is the executor's inject (the shared
route): the computation starts under a fresh token and the continuation it leaves is delivered through that
inject — unless `op` is wrapped by `LeanIn.Async.Service.Local.onOwner`, which leaves the wrapped computation's
registration and wake path unchanged but delivers its continuation to the service entry's carrier instead.
`op` is any `Task.Async α`, including a `Task.EAsync ε α` (which is `Task.Async (Except ε α)`), and
`resume` receives its result unchanged.

This direct-caller form carries no failure channel: a raw `IO.Error` thrown by `op.step` or by an item pushed
through its context routes keeps propagating to the carrier that ran it (the direct-caller limit). The
compiled lowering of both awaiting spellings — `LeanIn.Async.awaitOp push op` and the backend-neutral
`LeanIn.Async.Machine.awaitOp push op` — emits
`LeanIn.Async.Machine.awaitOp (LeanIn.Async.Machine.ContextRoute.mk __asyncLocal push) op resume fail` for a
non-pinned body, threading the state runner's hidden local through the route value. Its guarded
`LeanIn.Async.Machine.Awaitable` instance for the context route and a `Task.Async` routes a synchronous
`op.step` throw, a throw from an item under the awaited context token, and a throw from any item pushed
through the awaited context routes (`resume`, `routeAt`, `resumeShared`) once into the machine's failure
channel `fail`; the plain-route `Awaitable` instance delegates with an empty local (`{ local := {}, push :=
push }`) for direct/compat `Machine.awaitOp` callers. A pinned-body machine lowers its op-route awaits
through the local-first `(LeanIn.Runtime.PinnedConn.route c).awaitOp`, which builds the operation context from
the bound owner-lane context and the supplied local and keeps raw-throw propagation (the pinned-route limit).
`LeanIn.Async.StdAsync` supplies the instance whose route is `Unit` and whose computation is a
`Std.Async.Async` (generic over the local type). The resume value is `op`'s
result type. The compiler knows it for two channel operations spelled as `op`: a send
(`LeanIn.Task.Sync.Channel.send ch v`, qualified or with the namespace open) yields `SendResult`, and a
receive (`Channel.recv ch`) yields `RecvResult α` when `ch` is a threaded parameter whose declared type is
`LeanIn.Task.Sync.Channel α` with the head resolved against the environment. Any other computation's result
type is unknown from the effect, so a binding that lives into the next state is ascribed:

```lean
async def fetch (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (op : LeanIn.Task.EAsync IO.Error ByteArray) : ByteArray := do
  let answer : Except IO.Error ByteArray := await (LeanIn.Async.awaitOp push op)
  match answer with
  | .ok bytes => return bytes
  | .error e => throw e
```

Cancellation is the operation's own: the stop handle a transport operation takes is what a caller resolves.
This form creates the computation's token, but nothing outside can reach it, and it does not cancel a
computation that ignores its stop handle.

This direct public function runs with an **empty ambient `Local`**: it uses `Ctx.unbound`, which has `{}`, and
keeps raw-throw propagation. A machine body, by contrast, carries its entry `Local` in the hidden
`__asyncLocal` runner parameter; compiled lowering emits `Machine.awaitOp (Machine.ContextRoute.mk
__asyncLocal push)` for non-pinned bodies, whose guarded `Awaitable` instance installs `route.local` in its
ownerless operation context.
A compiled pinned-body machine — its carried connection parameter's declared type resolving to
`LeanIn.Runtime.PinnedConn` — does not lower through this direct form: its op-route awaits lower through the
local-first `(LeanIn.Runtime.PinnedConn.route c).awaitOp`, which builds the operation context with the supplied
local from the bound owner-lane context and commits the caller's continuation onto the connection owner lane.
Non-pinned compiled machines run under an ownerless context with the runner's hidden `Local`, `ownerWake :=
none`, `executorToken := none`, and routes that wrap every item pushed through `resume`, `routeAt` and
`resumeShared` with the awaited-item guard. A non-pinned compiled machine's awaited computation runs under that
ownerless operation context, so the task-op worker and owner-lane observations (`Task.Async.currentOwnerLane?`,
`Task.Async.worker?`) answer `none` there; a `PinnedConn`-carried pinned body lowers through
`(PinnedConn.route c).awaitOp` with the bound connection owner-lane context and observes that lane.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def awaitOp {α : Type} (push : LeanIn.Task.Item → BaseIO Unit)
    (op : LeanIn.Task.Async α) (resume : α → IO Unit) : IO Unit := do
  let cancel ← LeanIn.Task.Cancel.new
  op.step (fun v _ => resume v) (LeanIn.Task.Ctx.unbound cancel push)

/-- The LeanIn backend of the neutral awaiting form on a `Machine.ContextRoute LeanIn.Task.Local
(LeanIn.Task.Item → BaseIO Unit)`: `route.push` is the executor's inject and `route.local` is installed as
the ambient `Local` of the ownerless operation context. The pending computation is a `Task.Async`, started
under that ownerless operation context whose `resume`, `routeAt` and `resumeShared` routes wrap every item
they push. The continuation receives the computation's own result (a `Task.EAsync`'s `Except` stays in the
value). A raw `IO.Error` thrown by the computation's synchronous step, by an item scheduled under the await
context token, or by any item pushed through those awaited context routes is routed once to the machine's
failure channel `fail`: the operation's token is minted through `Cancel.freshCleanup` with a step-failure
handler (`Item.fireWith` sets that token first, so later queued steps of the awaited item set are skipped), a
synchronous `op.step` throw is caught, sets the token, and invokes `fail` once, and each wrapped item action
catches a raw throw at the route boundary before `Item.fireWith`'s token-handler catch, sets the awaited
token, and enters the same arbitration. The wrapped item keeps its own `cancel` field, so `Item.fireWith`
skips a cancelled item before the wrapped action runs. The first terminal outcome — result or failure — wins,
so a throw after the result was delivered, or after failure was already delivered, is rethrown rather than
delivering `fail` twice, and a result arriving after failure is dropped. Normal completion, typed failure,
transport abort and cancellation all resume through the continuation unchanged, and a throw from `resume`
itself is rethrown to the caller rather than converted to `fail`.

Explicit limits remain outside this guard: a raw throw raised inline inside a callback invoked by an item whose
route or token belongs to another context and which was not pushed through these awaited context routes; direct
public `LeanIn.Async.awaitOp`; the pinned `PinnedConnRoute.awaitOp`; and hand-written `Task.Async.spawn`,
`Async.finallyWith` and `Process.withSpawn` bodies.

**Operation-context observation.** The ownerless operation context carries `route.local` (`«local» :=
route.local`), no owner wake, no executor token and no recorded worker, so the task-op worker and owner-lane
observations (`Task.Async.currentOwnerLane?`, `Task.Async.worker?`) answer `none` when awaited through this
instance while the awaited computation observes the machine's hidden `Local` when compiled lowering wraps
`Machine.ContextRoute.mk __asyncLocal push`. The plain-route `Awaitable` instance below delegates here with an
empty local (`{ local := {}, push := push }`), preserving the context-less compatibility behavior. A
`PinnedConn`-carried pinned body does not use either instance: its op-route awaits lower through
`(PinnedConn.route c).awaitOp` with the supplied local and the bound connection owner-lane context and observe
that lane. -/
instance {α : Type} :
    Machine.Awaitable (Machine.ContextRoute LeanIn.Task.Local (LeanIn.Task.Item → BaseIO Unit))
      (LeanIn.Task.Async α) α where
  await := fun route op resume fail => do
    let push := route.push
    -- The delivery state: one atomic word, `0` pending and nonzero once a terminal outcome is claimed.
    -- `fetchAddRelaxed` returns the prior value, so exactly one caller — the first terminal outcome among the
    -- result, the token's step-failure handler, the route-item guard and the synchronous catch — observes `0`
    -- and wins; the word carries no data, only the winner.
    let delivery ← LeanIn.Runtime.AtomicUInt64.new 0
    let onFailure : IO.Error → IO Unit := fun e => do
      if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed delivery 1) == 0 then fail e
      else throw e
    let cancel ← LeanIn.Task.Cancel.freshCleanup onFailure
    -- Wrap every item pushed through the awaited context's routes, keeping the item's own `cancel` field so
    -- `Item.fireWith` still skips a cancelled item before the action runs. The action catches a raw throw before
    -- `Item.fireWith`'s token-handler catch, sets the awaited token, and enters the same single-terminal
    -- arbitration: an already-delivered result or failure is not overwritten and the raw error rethrows.
    let wrapItem (it : LeanIn.Task.Item) : LeanIn.Task.Item :=
      { it with act := fun i => do
          try
            it.act i
          catch e =>
            if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed delivery 1) == 0 then
              LeanIn.Task.Cancel.set cancel
              fail e
            else
              throw e }
    let wrappedRoute : LeanIn.Task.Item → BaseIO Unit := fun it => push (wrapItem it)
    -- The ownerless operation context, built as one literal: the awaited routes wrap every pushed item,
    -- `route.local` is the ambient Local, and no owner lane, executor token or worker is recorded.
    let ctx : LeanIn.Task.Ctx :=
      { cancel := cancel
        resume := wrappedRoute
        routeAt := fun _ => wrappedRoute
        resumeShared := wrappedRoute
        ownerWake := none
        executorToken := none
        «local» := route.local
        workerKnown := false }
    try
      op.step (fun v _ => do
        if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed delivery 1) == 0 then resume v) ctx
    catch e =>
      if (← LeanIn.Runtime.AtomicUInt64.fetchAddRelaxed delivery 1) == 0 then
        LeanIn.Task.Cancel.set cancel
        fail e
      else
        throw e

/-- The direct-route LeanIn awaiting instance: delegates to the context-route instance above with an empty
ambient `Local`, preserving the existing context-less behavior for direct `Machine.awaitOp push op` callers
and custom routes. -/
instance {α : Type} :
    Machine.Awaitable (LeanIn.Task.Item → BaseIO Unit) (LeanIn.Task.Async α) α where
  await := fun push op resume fail =>
    Machine.Awaitable.await
      (ρ := Machine.ContextRoute LeanIn.Task.Local (LeanIn.Task.Item → BaseIO Unit))
      { «local» := {}, push := push } op resume fail

/-- A compiled machine body's terminal outcome as observed by `finallyDirect`/`finallyEntry`: a value, a typed
failure in the family's raise type, or a transport abort. -/
private inductive BracketBodyOutcome (ε α : Type) where
  | ok (v : α)
  | fail (e : ε)
  | abort (reason : IO.Error)

/-- The finalizer's terminal outcome in a counted-cleanup entry: still open, handed off successfully, failed in
the typed channel, aborted through the transport abort destination, or failed through a raw step failure. -/
private inductive BracketFinState (ε : Type) where
  | open
  | done
  | typedFail (e : ε)
  | aborted (reason : IO.Error)
  | ioFail

/-- The refusal a pinned finalizer dispatch reports through its counted slot when the connection owner's lane
no longer admits work. -/
private def finalizerOwnerRefusedMessage : String :=
  "async finalizer: the connection's owner lane refused the finalizer dispatch because its executor stopped accepting pinned work; the finalizer was not run"

/-- **Run a compiled machine body with its finalizer on every terminal channel, without a task token.**

The body receives completion callbacks whose `done`, `fail` and abort paths all route through one arbitration:
the first terminal outcome starts `fin` exactly once, and the finalizer's own outcome decides what the caller's
`done`/`abort` observes. A finalizer successful handoff preserves the body outcome (value, typed failure, or
abort); a finalizer typed failure calls `done.fail` and wins over both the body value and a body typed failure;
a finalizer abort calls `abort` and wins over the body outcome. A body abort runs the finalizer before calling
`abort` unless the finalizer failed or aborted. This is the completion wrapper a generated `runWithAbort` uses
so that spawn, spawn-await and direct machine calls all run the finalizer before delivering or aborting.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def finallyDirect {ε α : Type}
    (body : CompletionOf ε α → AbortDestination → IO Unit)
    (fin : (Unit → IO Unit) → (ε → IO Unit) → AbortDestination → IO Unit)
    (done : CompletionOf ε α) (abort : AbortDestination) : IO Unit := do
  let bodyCell ← Std.Mutex.new (none : Option (BracketBodyOutcome ε α))
  let finCell ← Std.Mutex.new (none : Option (BracketFinState ε))
  let startFin (out : BracketBodyOutcome ε α) : IO Unit := do
    let first ← bodyCell.atomically do
      match ← get with
      | none => set (some out); return true
      | some _ => return false
    if !first then return
    let claimFin (state : BracketFinState ε) : IO Bool :=
      finCell.atomically do
        match ← get with
        | none => set (some state); return true
        | some _ => return false
    let finish (state : BracketFinState ε) (deliver : IO Unit) : IO Unit := do
      if ← claimFin state then deliver
    fin
      (fun () => finish .done (match out with
        | .ok v => done.done v
        | .fail e => done.fail e
        | .abort reason => abort reason))
      (fun e => finish (.typedFail e) (done.fail e))
      (fun reason => finish (.aborted reason) (abort reason))
  body
    ({ done := fun v => startFin (.ok v), fail := fun e => startFin (.fail e) } : CompletionOf ε α)
    (fun reason => startFin (.abort reason))

/-- The shared counted-cleanup core behind `finallyEntry` and `finallyEntryPinned`. `push` is the route the
ordinary-completion cleanup waiter resumes on; `place` schedules the finalizer's first item with a fresh cleanup
token, invoking `complete` with an error if the placement route refuses the dispatch. -/
private def finallyEntryCore {ε α : Type}
    [LeanIn.Runtime.IntoRaise ε] [LeanIn.Runtime.OutOfRaise ε]
    (body : CompletionOf ε α → AbortDestination → IO Unit)
    (fin : (Unit → IO Unit) → (ε → IO Unit) → AbortDestination → IO Unit)
    (k : Except ε α → LeanIn.Task.Ctx → IO Unit)
    (abortDest : AbortDestination)
    (ctx : LeanIn.Task.Ctx)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (place : (LeanIn.Task.Ctx → IO Unit) → LeanIn.Task.Cancel →
      (Except IO.Error Unit → IO Unit) → IO Unit) : IO Unit := do
  let finState ← Std.Mutex.new BracketFinState.open
  let claim (state : BracketFinState ε) : IO Bool :=
    finState.atomically do
      match ← get with
      | .open => set state; return true
      | _ => return false
  let current : IO (BracketFinState ε) := finState.atomically do return (← get)
  let deliver (out : BracketBodyOutcome ε α) (cleanup : Except IO.Error Unit)
      (state : BracketFinState ε) (ctx' : LeanIn.Task.Ctx) : IO Unit := do
    match state with
    | .typedFail e => k (.error e) ctx'
    | .aborted reason => abortDest reason
    | .done =>
        match out with
        | .ok v => k (.ok v) ctx'
        | .fail e => k (.error e) ctx'
        | .abort reason => abortDest reason
    | _ =>
        match cleanup with
        | .error e => k (.error (LeanIn.Runtime.IntoRaise.ofIOError e)) ctx'
        | .ok () =>
            match out with
            | .ok v => k (.ok v) ctx'
            | .fail e => k (.error e) ctx'
            | .abort reason => abortDest reason
  let start : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete => do
    let fresh ← LeanIn.Task.Cancel.freshCleanup (fun e => do
      let won ← claim .ioFail
      if won then complete (.error e)
      else match ← current with
        | .ioFail => pure ()
        | _ => throw e)
    let act : LeanIn.Task.Ctx → IO Unit := fun _ =>
      fin
        (fun () => do
          if ← claim .done then complete (.ok ()))
        (fun e => do
          if ← claim (.typedFail e) then
            complete (.error (LeanIn.Runtime.OutOfRaise.toIOError e)))
        (fun reason => do
          if ← claim (.aborted reason) then complete (.error reason))
    place act fresh complete
  match ← LeanIn.Task.Cancel.registerCleanup ctx.cancel start with
  | none =>
      start (fun _ => pure ())
      body
        ({ done := fun v => k (.ok v) ctx, fail := fun e => k (.error e) ctx } : CompletionOf ε α)
        abortDest
  | some id =>
      let finishBody (out : BracketBodyOutcome ε α) : IO Unit := do
        match ← LeanIn.Task.Cancel.beginOrdinaryCleanup ctx.cancel id push with
        | some h =>
            (LeanIn.Task.Async.await h).step
              (fun cleanup ctx' => do deliver out cleanup (← current) ctx')
              ctx
        | none => do deliver out (.ok ()) (← current) ctx
      body
        ({ done := fun v => finishBody (.ok v), fail := fun e => finishBody (.fail e) } :
            CompletionOf ε α)
        (fun reason => finishBody (.abort reason))

/-- **Run a compiled machine's entry under a counted-cleanup finalizer on the captured shared route.**

Registers the finalizer before the body's first step, so cancellation before registration runs no finalizer and
cancellation after registration runs it exactly once through the task token's counted-cleanup protocol. The
finalizer's first item is dispatched on the captured shared route (`ctx.resumeShared`) under a fresh cleanup
token carrying the step-failure handler, and its resumed steps follow the firing worker. Ordinary completion
claims the slot, awaits the cleanup cell and delivers the body's outcome only after the slot is accounted:
a finalizer typed failure is delivered as the machine's typed failure and wins over the body value or typed
failure; a finalizer abort goes to `abortDest`; a raw cleanup failure is mapped once through `IntoRaise` and
delivered as the machine's typed failure; a successful finalizer preserves the body's value, failure or abort.
On cancellation the task layer preserves the cancellation outcome and publishes the finalizer's failure on the
cleanup-result channel. A refused registration starts the finalizer without a settlement to report to and runs
the body directly.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def finallyEntry {ε α : Type}
    [LeanIn.Runtime.IntoRaise ε] [LeanIn.Runtime.OutOfRaise ε]
    (body : CompletionOf ε α → AbortDestination → IO Unit)
    (fin : (Unit → IO Unit) → (ε → IO Unit) → AbortDestination → IO Unit)
    (k : Except ε α → LeanIn.Task.Ctx → IO Unit)
    (abortDest : AbortDestination)
    (ctx : LeanIn.Task.Ctx) : IO Unit :=
  finallyEntryCore body fin k abortDest ctx ctx.resumeShared fun act fresh _ => do
    let item := LeanIn.Task.Item.ofDeferred { ctx with cancel := fresh } act
    ctx.resumeShared item

/-- **Run a compiled machine's entry under a counted-cleanup finalizer placed on the connection owner lane.**

The owner-lane counterpart of `finallyEntry` for a pinned-body machine (`c : PinnedConn`): the finalizer's first
item is dispatched through `(PinnedConn.route c).admissionPush` under a context built by `route.opCtx` with a
fresh cleanup token and the entry `ctx.«local»` as its ambient `Local`, so its awaits and user effects run on the
connection's owner lane through the pinned-body lowering; the ordinary-completion waiter resumes on that same
owner lane. Internal delivery and child callbacks
may still run on the completing carrier, while caller-visible effects of the pinned body and its finalizer run on
the owner lane. A refused owner-lane admission accounts the counted slot with a failure rather than leaving the
cancellation publication waiting.
**Awaitability:** plumbing — runtime plumbing/registry substrate; not machine-awaitable. -/
def finallyEntryPinned {ε α : Type}
    [LeanIn.Runtime.IntoRaise ε] [LeanIn.Runtime.OutOfRaise ε]
    (c : LeanIn.Runtime.PinnedConn)
    (body : CompletionOf ε α → AbortDestination → IO Unit)
    (fin : (Unit → IO Unit) → (ε → IO Unit) → AbortDestination → IO Unit)
    (k : Except ε α → LeanIn.Task.Ctx → IO Unit)
    (abortDest : AbortDestination)
    (ctx : LeanIn.Task.Ctx) : IO Unit :=
  let route := LeanIn.Runtime.PinnedConn.route c
  let ownPush : LeanIn.Task.Item → BaseIO Unit := fun item => do
    let _ ← route.admissionPush item
    pure ()
  finallyEntryCore body fin k abortDest ctx ownPush fun act fresh complete => do
    let cleanupCtx := { route.opCtx fresh ownPush with «local» := ctx.«local» }
    let item := LeanIn.Task.Item.ofDeferred cleanupCtx act
    match ← route.admissionPush item with
    | .accepted => pure ()
    | .refused  => complete (.error (.userError finalizerOwnerRefusedMessage))

open Lean Lean.Macro Lean.Parser.Term

/-- Drop leading `forall` binders from a declaration type, leaving its result type. -/
private meta partial def dropForalls : Expr → Expr
  | .forallE _ _ b _ => dropForalls b
  | e => e

/-- The cell element type `Except ε R` of a generated `spawn` declaration, read from its own type
`… → IO (LeanIn.Runtime.RawCell (Except ε R))`. -/
private meta def spawnResultTypeOf? (env : Environment) (decl : Name) : Option Expr := do
  let some info := env.find? decl | none
  let isConst (e : Expr) (n : Name) : Bool :=
    match e.getAppFn with
    | .const m _ => m == n
    | _ => false
  let ret := dropForalls info.type
  let retArgs := ret.getAppArgs
  if !(isConst ret ``IO) || retArgs.size != 1 then none else
  let cellTy := retArgs[0]!
  let cellArgs := cellTy.getAppArgs
  if !(isConst cellTy ``LeanIn.Runtime.RawCell) || cellArgs.size != 1 then none else
  let exTy := cellArgs[0]!
  let exArgs := exTy.getAppArgs
  if !(isConst exTy ``Except) || exArgs.size != 2 then none else
  some exTy

/-- The name without its last component, when one exists — the machine a generated `Foo.spawnAwait`
spells beside. -/
private meta def dropLastComponent? : Name → Option Name
  | .str p _ => some p
  | _ => none

/-- The internal state field carrying a machine's abort destination. -/
private meta def asyncAbortField : Name := `__asyncAbort

/-- The hidden fixed local parameter name on generated runners and state helpers (`LeanIn.Task.Local`),
never a state field. -/
private meta def asyncLocalField : Name := `__asyncLocal

/-- The machine's result type `R` of a generated `spawnAwait` declaration, read from the sibling spawn's
own type `IO (LeanIn.Runtime.RawCell (Except ε R))` — the `Except`'s second argument. -/
private meta def spawnAwaitResultTypeOf? (env : Environment) (decl : Name) : Option Expr := do
  let some machineName := dropLastComponent? decl | none
  let spawnDecl :=
    if env.contains (machineName ++ `spawn) then machineName ++ `spawn
    else mkPrivateName env (machineName ++ `spawn)
  let some exTy := spawnResultTypeOf? env spawnDecl | none
  exTy.getAppArgs[1]?

/-- Whether `cty` — the declared type of a declaration's carried connection parameter — elaborates to
`LeanIn.Runtime.PinnedConn` up to definitional equality, so an abbreviation or an opened name resolves to it.
A type that fails to elaborate or is not definitionally `PinnedConn` falls back to non-pinned. -/
private meta def isPinnedConnType (cty : Term) : Lean.Elab.Command.CommandElabM Bool := do
  try
    Lean.Elab.Command.liftTermElabM do
      let ty ← Lean.Elab.Term.elabType cty
      Lean.Meta.isDefEq ty (Lean.mkConst ``LeanIn.Runtime.PinnedConn)
  catch _ => pure false

/-- Internal term syntax the machine compiler emits for a spawn's cell element type: the elaborator reads
`Except ε R` from the spawn declaration's own `IO (RawCell (Except ε R))` type in the environment, so the
generated state field carries the exact result type without an annotation at the surface. -/
syntax (name := spawnResultType) "%spawnResultType" ident : term

@[term_elab spawnResultType]
meta def elabSpawnResultType : Lean.Elab.Term.TermElab := fun stx _ => do
  let name := stx[1].getId.eraseMacroScopes
  let env ← getEnv
  let decl := if env.contains name then name else mkPrivateName env name
  unless LeanIn.Async.spawnAttr.hasTag env decl do
    throwError s!"internal: `{decl}` is not the spawn of a compiled machine"
  let some cellElem := spawnResultTypeOf? env decl
    | throwError s!"internal: the spawn `{decl}` does not return \
        `IO (LeanIn.Runtime.RawCell (Except ε R))`"
  pure cellElem

/-- Internal term syntax the machine compiler emits for a spawn-await's result type: the elaborator reads
the machine's result `R` — the `Except`'s second argument in the sibling spawn's own
`IO (LeanIn.Runtime.RawCell (Except ε R))` type in the environment — so the generated state field carries
the exact result type without an annotation at the surface. -/
syntax (name := spawnAwaitResultType) "%spawnAwaitResult" ident : term

@[term_elab spawnAwaitResultType]
meta def elabSpawnAwaitResultType : Lean.Elab.Term.TermElab := fun stx _ => do
  let name := stx[1].getId.eraseMacroScopes
  let env ← getEnv
  let decl := if env.contains name then name else mkPrivateName env name
  unless LeanIn.Async.spawnAttr.hasTag env decl do
    throwError s!"internal: `{decl}` is not the spawn-await of a compiled machine"
  let some resTy := spawnAwaitResultTypeOf? env decl
    | throwError s!"internal: the spawn-await `{decl}` cannot read its machine's result type — \
        the sibling spawn beside it does not return \
        `IO (LeanIn.Runtime.RawCell (Except ε R))`"
  pure resTy

/-- A callback declaration inside an `async def` body: `callback <name> : <R> := do <body>`. -/
syntax (name := asyncCallbackDecl) (priority := high) "callback " ident " : " term " := " doSeq : doElem

/-- A finalizer declaration inside an `async def` body: `finally do <body>`. It is a top-level item of the
enclosing `async def`, at most one per declaration, and declares the finalizer for the whole body. -/
syntax (name := asyncFinallyDecl) (priority := high) "finally" doSeq : doElem

/-- The await-position invocation of a callback declared in the same `async def`: `callback <name>`.
The `async def` elaborator consumes this form; no term elaborator gives it a meaning outside that body. -/
syntax (name := asyncCallbackInvoke) "callback " ident+ : term

/-- The callback names an invocation term mentions, when the term is the callback-invocation syntax.
More than one name is kept so the classifier can report the no-argument surface. -/
private meta def callbackInvocationIds? (s : Syntax) : Option (List Ident) :=
  match s with
  | `(callback $ids:ident*) => some ids.toList
  | _ => none

/-- One callback family's resolved signature: the declaration name, its result type, and the enclosing
declaration's parameters it captures (in the enclosing declaration's authored order). -/
private structure CallbackSig where
  name : Name
  resTy : Term
  captures : List (Name × Term)
  deriving Inhabited

/-- A parsed do-item: a node in the body's tree. `contStmt` is internal — a hoisted continuation marker. -/
private inductive Item where
  | pureBind (pat : Syntax) (ty? : Option Term) (term : Syntax)  -- `let <pat> := e` / `let <pat> : T := e`
  | pureStmt (term : Syntax)                     -- a bare `e`
  | await (bound? : Option Name) (ty? : Option Term) (term : Syntax) -- `let x := await e` / `let x : T := await e` / `await e`
  | if_ (cond : Syntax) (then_ else_ : List Item)
  | match_ (scrut : Syntax) (arms : List (Syntax × List Item))
  | while_ (cond : Syntax) (body : List Item)    -- `while c do body`
  | for_ (x : Ident) (xs : Syntax) (body : List Item)  -- `for x in xs do body`
  | break_                                       -- `break` (innermost `while`)
  | continue_                                    -- `continue` (innermost `while`)
  | recurse
  | halt                                         -- `halt` (the machine returns, must end a path)
  | return_ (value : Syntax)                     -- `return e` in a result-bearing declaration
  | throw_ (error : Syntax)                      -- `throw e`, delivered as `.error` in a result-bearing declaration
  | doTry (body : List Item) (errPat : Syntax) (handler : List Item)  -- `try body catch pat => handler`
  | callback (name : Name) (resTy : Term) (body : List Item)  -- `callback <name> : R := do body`
  | finally (body : List Item)                   -- `finally do body`
  | goto (idx : Nat) (args : List Name)          -- internal: jump to a specific state
  | contStmt (term : Term)                       -- internal: a hoisted continuation
  deriving Inhabited

/-- The name a declaration written as `n` was declared under: `n` itself, or — in a module, outside a
`public section` — its private form. -/
private meta def declaredName (env : Environment) (n : Name) : Name :=
  if env.contains n then n else mkPrivateName env n

/-- Recursively unwrap `doSeqIndent`/`doSeq`/`doSeqItem`/`doNested`/`null` down to the doElems. -/
private meta partial def doElemsOf (s : Syntax) : List Syntax :=
  match s.getKind with
  | `Lean.Parser.Term.doSeqIndent => s.getArgs.toList.flatMap doElemsOf
  | `Lean.Parser.Term.doSeq => s.getArgs.toList.flatMap doElemsOf
  | `Lean.Parser.Term.doSeqItem => s.getArgs.toList.flatMap doElemsOf
  | `Lean.Parser.Term.doNested => s.getArgs.toList.flatMap doElemsOf
  | `null => s.getArgs.toList.flatMap doElemsOf
  | _ => if s.isAtom then [] else [s]

/-- Collect the `matchAlt` nodes from a `matchAlts` node. -/
private meta partial def matchAltNodesOf (s : Syntax) : List Syntax :=
  if s.isOfKind `Lean.Parser.Term.matchAlt then [s]
  else
    match s with
    | .node _ _ args => args.toList.flatMap matchAltNodesOf
    | _ => []

mutual
private meta partial def parseItems (stx : Syntax) : MacroM (List Item) :=
  (doElemsOf stx).mapM parseItem

/-- Parse one do-item, recursing into `if` branches. -/
private meta partial def parseItem (d : Syntax) : MacroM Item := do
  match d with
  | `(doElem| let $x:ident : $ty:term := await $e) => return .await (some x.getId) (some ⟨ty⟩) e
  | `(doElem| let $x:ident := await $e) => return .await (some x.getId) none e
  | `(doElem| await $e) => return .await none none e
  | `(doElem| let $x:ident : $ty:term := $e) => return .pureBind x (some ⟨ty⟩) e
  | `(doElem| let $x:ident := $e) => return .pureBind x none e
  | `(doElem| let $p:term := $e) => return .pureBind p none e   -- destructuring `let (a, b) := e`
  | `(doElem| if $c:term then $t:doSeq else $e:doSeq) =>
    return .if_ c (← parseItems t) (← parseItems e)
  | `(doElem| if $c:term then $t:doSeq) =>
    return .if_ c (← parseItems t) []
  | `(doElem| match $s:term with $alts:matchAlts) =>
    -- Keep each `matchAlt` node whole; its body (arg 3) is parsed into items, its pattern (arg 1) is reused verbatim.
    let arms ← (matchAltNodesOf alts.raw).mapM (fun nd => do pure (nd, ← parseItems (nd.getArg 3)))
    return .match_ s arms
  | `(doElem| while $c:term do $b:doSeq) =>
    return .while_ c (← parseItems b)
  | `(doElem| for $x:ident in $xs:term do $b:doSeq) =>
    return .for_ x xs (← parseItems b)
  | `(doElem| break) => return .break_
  | `(doElem| continue) => return .continue_
  | `(doElem| recurse) => return .recurse
  | `(doElem| halt) => return .halt
  | `(doElem| return $e:term) => return .return_ e
  | `(doElem| throw $e:term) => return .throw_ e
  | `(doElem| callback $x:ident : $ty:term := $body:doSeq) =>
    return .callback x.getId.eraseMacroScopes ⟨ty⟩ (← parseItems body)
  | `(doElem| finally $body:doSeq) =>
    return .finally (← parseItems body)
  | `(doElem| try $b:doSeq catch _ => $h:doSeq) =>
    return .doTry (← parseItems b) (mkIdent `_) (← parseItems h)
  | `(doElem| try $b:doSeq catch $x:ident => $h:doSeq) =>
    return .doTry (← parseItems b) x (← parseItems h)
  | `(doElem| $e:term) => return .pureStmt e
  | _ => Macro.throwError s!"async: unsupported do-item: {d}"
end

/-- The names used anywhere in a term (free variables a state might need). Dot-notation like `m.feed` is a
single compound identifier, so we collect each identifier's **root** as well as its full form — the root is the
local variable a state must carry, the full form never matches one. A callback invocation `callback <name>` is
a use of every parameter that callback captures, so the invocation keeps those captures live. -/
private meta partial def usedNames (callbacks : List CallbackSig) (stx : Syntax) (acc : List Name := []) :
    List Name :=
  match callbackInvocationIds? stx with
  | some ids =>
    ids.foldl (fun a id =>
      match callbacks.find? (fun c => c.name == id.getId.eraseMacroScopes) with
      | some sig => sig.captures.foldl (fun a (p, _) => p :: p.getRoot :: a) a
      | none => a) acc
  | none =>
    match stx with
    | .ident _ _ n _ => n :: n.getRoot :: acc
    -- A receiver-less dot head (`.ok`, `.error`, `.2`) is a constructor or projection, never a variable a
    -- state could carry — skip the node whole. (A dotted name like `m.feed` is a plain compound ident and
    -- still carries its root `m`.)
    | .node _ `Lean.Parser.Term.dotIdent _ => acc
    | .node _ _ args => args.foldl (fun a s => usedNames callbacks s a) acc
    | _ => acc

/-- The names bound by a pattern (for scope and liveness). Pattern semantics, from the syntax alone: an
identifier **applied to sub-patterns** is a constructor head, never a binding (`some (.ok …)`, `.ok …`), so
the head of an application is skipped and only its arguments are searched; a bare identifier may be a variable
or a nullary constructor — the syntax cannot tell those apart (`none` and `true` resolve only against the
expected type), so they are taken as bindings, which is inert unless the same name is also used as a bare term
after a suspension, where the field-type inference then fails loudly with the name. A preresolved identifier
is a constructor and is skipped as well, where the caller's syntax carries resolution. -/
private meta partial def patBoundNames (stx : Syntax) (acc : List Name := []) : List Name :=
  match stx with
  | .ident _ _ n pre => if n.isAnonymous || n == `_ || !pre.isEmpty then acc else n :: acc
  -- The head of an application is the constructor (`some x`, `.ok x`); only the arguments bind.
  | .node _ `Lean.Parser.Term.app args =>
    (args[1:].foldl (fun a s => patBoundNames s a) acc)
  -- A receiver-less dot head (`.ok`, `.none`) is a constructor wherever it appears, bare or applied.
  | .node _ `Lean.Parser.Term.dotIdent _ => acc
  | .node _ _ args => args.foldl (fun a s => patBoundNames s a) acc
  | _ => acc

/-- The caught-error binder's name when the `catch` pattern is an identifier (`_` has none). -/
private meta def errPatName? (s : Syntax) : Option Name :=
  match s with
  | .ident _ _ n _ => if n.isAnonymous || n == `_ then none else some n.eraseMacroScopes
  | _ => none

/-- Alpha-rename every local identifier rooted at `src` to `dst` inside a syntax tree. -/
private meta partial def renameSyntax (src dst : Name) (s : Syntax) : Syntax :=
  match s with
  | .ident info raw n pre =>
    if n.eraseMacroScopes.getRoot == src then
      .ident info raw (n.eraseMacroScopes.replacePrefix src dst) pre
    else .ident info raw n pre
  | .node info k args => .node info k (args.map (renameSyntax src dst))
  | _ => s

/-- Rename a term's identifiers. -/
private meta def renameTerm (src dst : Name) (t : Term) : Term := ⟨renameSyntax src dst t.raw⟩

/-- Alpha-rename the caught binder through an item tree, including its own nested binders and
`try`/`catch` forms, so the handler's internal field name never collides with an outer variable. -/
private meta partial def renameItem (src dst : Name) (it : Item) : Item :=
  match it with
  | .pureBind pat ty? e =>
    .pureBind (renameSyntax src dst pat) (ty?.map (renameTerm src dst)) (renameSyntax src dst e)
  | .pureStmt e => .pureStmt (renameSyntax src dst e)
  | .await b ty? e =>
    .await (b.map (fun n => if n.eraseMacroScopes == src then dst else n))
      (ty?.map (renameTerm src dst)) (renameSyntax src dst e)
  | .if_ c t e => .if_ (renameSyntax src dst c) (t.map (renameItem src dst)) (e.map (renameItem src dst))
  | .match_ s arms =>
    .match_ (renameSyntax src dst s)
      (arms.map (fun (nd, b) => (renameSyntax src dst nd, b.map (renameItem src dst))))
  | .while_ c b => .while_ (renameSyntax src dst c) (b.map (renameItem src dst))
  | .for_ x xs b =>
    .for_ (if x.getId.eraseMacroScopes == src then mkIdent dst else x)
      (renameSyntax src dst xs) (b.map (renameItem src dst))
  | .return_ e => .return_ (renameSyntax src dst e)
  | .throw_ e => .throw_ (renameSyntax src dst e)
  | .contStmt t => .contStmt (renameTerm src dst t)
  | .doTry b p h =>
    .doTry (b.map (renameItem src dst)) (renameSyntax src dst p) (h.map (renameItem src dst))
  | .callback n ty b => .callback n (renameTerm src dst ty) (b.map (renameItem src dst))
  | .finally b => .finally (b.map (renameItem src dst))
  | it => it

/-- All names used in a list of items (for liveness). -/
private meta partial def usedInItems (callbacks : List CallbackSig) (items : List Item) : List Name :=
  items.flatMap (go callbacks)
where
  go (callbacks : List CallbackSig) : Item → List Name
  | .pureBind _ _ e => usedNames callbacks e
  | .pureStmt e => usedNames callbacks e
  | .await _ _ e => usedNames callbacks e
  | .if_ c t e => usedNames callbacks c ++ usedInItems callbacks t ++ usedInItems callbacks e
  | .match_ s arms => usedNames callbacks s ++ arms.flatMap (fun (_, b) => usedInItems callbacks b)
  | .while_ c b => usedNames callbacks c ++ usedInItems callbacks b
  | .for_ _ xs b => usedNames callbacks xs ++ usedInItems callbacks b
  | .doTry b pat h =>
    let err? := errPatName? pat
    usedInItems callbacks b ++ (usedInItems callbacks h).filter (fun n => match err? with
      | some e => n.eraseMacroScopes != e
      | none => true)
  | .break_ => []
  | .continue_ => []
  | .recurse => []
  | .halt => []
  | .return_ e => usedNames callbacks e
  | .throw_ e => usedNames callbacks e
  | .callback _ _ b => usedInItems callbacks b
  | .finally b => usedInItems callbacks b
  | .goto _ args => args
  -- A hoisted continuation is a jump term: the fields it passes are used exactly here.
  | .contStmt t => usedNames callbacks t

/-- Whether a list of items suspends anywhere (decides inline-vs-new-state for a continuation). -/
private meta partial def hasAwait (items : List Item) : Bool :=
  items.any fun
    | .await .. => true
    | .if_ _ t e => hasAwait t || hasAwait e
    | .match_ _ arms => arms.any (fun (_, b) => hasAwait b)
    | .while_ _ b => hasAwait b
    | .for_ _ _ b => hasAwait b
    | .doTry b _ h => hasAwait b || hasAwait h
    | .finally b => hasAwait b
    | _ => false

/-- A variable's binding, for field-type inference. -/
private inductive Bind where
  | conn                          -- the connection (a step parameter, never a field)
  | threaded (ty : Term)          -- a threaded parameter (its signature type)
  | recvRes                       -- `recvRaw` result ⇒ `ByteArray`
  | recvTimeoutRes                -- `recvTimeoutRaw` result ⇒ `Option (Except IO.Error (Option ByteArray))`
  | sendRes                       -- `sendRaw`/`sendAllRaw` result ⇒ `Except IO.Error Unit`
  | chanSendRes                   -- awaited `Channel.send` through `awaitOp` ⇒ `SendResult`
  | chanRecvRes (elem : Term)     -- awaited `Channel.recv` through `awaitOp` ⇒ `RecvResult elem`
  | unitRes                       -- awaited `Mutex.lock`/`Semaphore.acquire` through `awaitOp` ⇒ `Unit`
  | spawnCell (elem : Term)       -- awaited `Foo.spawn` ⇒ `RawCell (Except ε R)`
  | spawnJoin (elem : Term)       -- awaited `RawCell.await` on a spawn cell ⇒ `Except ε R`
  | spawnAwaitRes (r : Term)      -- awaited `Foo.spawnAwait` ⇒ the machine's result `R`
  | timerRetire                   -- awaited `timerRaw` ⇒ `IO Unit`, the retirement action
  | timeoutRes (elem : Term)      -- awaited `timeoutRaw` ⇒ `Option elem`, the race result
  | typed (ty : Term)             -- a pure binding with an ascription ⇒ its type
  | pureB                         -- pure-bound ⇒ inferred from use

/-- A generated state: its index, its (typed) fields, and its body. -/
private structure GenState where
  idx : Nat
  fields : List (Name × Term)
  body : Term

/-- The innermost loop's jump targets, for `break`/`continue`: the head state (with the fields to pass back
into it) and the exit state (with its fields). -/
private structure LoopCtx where
  head : Nat
  headFields : List Name
  exit : Nat
  exitFields : List Name

/-- The active `try` extent's fail-channel routing: every terminal that would route to the machine's fail
channel jumps to the handler entry state `idx`, passing the caught error and the handler's live fields. The
`types` list carries those fields' types so states inside the extent can carry a variable the handler needs
even when the rest of the body never mentions it. -/
private structure CatchRoute where
  idx : Nat
  fields : List Name
  types : List (Name × Term)

/-- The call-site return context for an inlined completion callback: `return e` binds the awaited binder (with
its ascription when present), checks `e` against the callback's result type, and continues with the caller's
continuation term. -/
private structure InlineRet where
  binder? : Option Name
  ty? : Option Term
  cont : Term
  resTy : Term

private structure Ctx where
  name : Name
  conn : Name
  pinnedBody : Bool := false       -- the carried connection parameter's declared type is `LeanIn.Runtime.PinnedConn`
  done : Option Name := none       -- the generated completion parameter, when the declaration has a result
  fail : Option Name := none       -- direct fail continuation of a callback machine (`__asyncFail`)
  direct : Bool := false           -- callback family: direct continuations, no `CompletionOf` cell
  threaded : List Name          -- the threaded field names (state 0's fields: every parameter)
  paramTys : List (Name × Term) -- every parameter with its signature type (for use-inference)
  env : Lean.Environment        -- the environment at elaboration (machine-runner checks: `.St` lookup)
  ns : Name                     -- the current namespace (relative machine names resolve against it)
  sourceNames : List Name := [] -- authored identifiers and fixed internal names, to keep generated locals fresh
  raiseTy : Term                -- the machine family's raise type `ε` (`IO.Error` when omitted)
  parent : Name := .anonymous   -- the enclosing `async def` name (callback invocation target prefix)
  callbacks : List CallbackSig := []  -- callbacks declared in the enclosing `async def`
  callbackBodies : List (Name × List Item) := []  -- declared callbacks' bodies, by callback name
  inlineCallbacks : List Name := []  -- policy-inlined callbacks reachable in this compilation
  wrapParams : Bool := false     -- bind fresh aliases for authored parameters at each state entry
  paramFields : List (Name × Term) := []  -- authored params (or callback captures) with types
  paramAliases : List (Name × Name) := [] -- authored/capture param -> fresh alias identifier
  pruneDead : Bool := false      -- drop dead threaded captures from states of a family without recurse
  mayRecurse : Bool := true      -- the family contains `recurse`, so every state keeps all threaded fields
  alwaysThreaded : List Name := [] -- internal continuations always carried as fields
  inlineLive : List Name := []   -- caller variables the inlined continuation reads
  inlineRet : Option InlineRet := none  -- call-site return context while compiling an inlined callback
  loops : List LoopCtx := []    -- the enclosing `while` loops, innermost first
  failTo : Option CatchRoute := none  -- the enclosing `try` extent's handler, when inside one
  rawSpecialize : Bool := false -- emit private state helpers and call them directly at transitions

/-- The explicit parameter types of a function type, in order: implicit and instance-implicit binders are
synthesized at the call site and are not written there, so they are not counted as arguments. -/
private meta partial def explicitParamTypes (e : Lean.Expr) : List Lean.Expr :=
  match e with
  | .forallE _ t b bi =>
    let rest := explicitParamTypes b
    if bi == .default then t :: rest else rest
  | _ => []

/-- The leading explicit parameter count of a `run`'s type, and whether its last explicit parameter is a
function. -/
private meta def piShape (e : Lean.Expr) : Nat × Bool :=
  let ts := explicitParamTypes e
  (ts.length, match ts.getLast? with
    | some t => t.isArrow || t.isForall
    | none => false)

/-- The type of the last explicit parameter of a function type, if there is one. -/
private meta def lastParamType (e : Lean.Expr) : Option Lean.Expr :=
  (explicitParamTypes e).getLast?

/-- Whether a type is `LeanIn.Async.CompletionOf ε α` or its `Completion α` abbrev. -/
private meta def isCompletionType (t : Lean.Expr) : Bool :=
  match t.getAppFn.constName? with
  | some n => n == ``LeanIn.Async.CompletionOf || n == ``LeanIn.Async.Completion
  | none => false

/-- The raise type `ε` of a completion parameter type `CompletionOf ε α`, or `IO.Error` for the
`Completion α` abbrev, when the head is recognized. -/
private meta def completionRaiseType? (t : Lean.Expr) : Option Lean.Expr :=
  match t.getAppFn.constName? with
  | some n =>
    if n == ``LeanIn.Async.CompletionOf then
      let args := t.getAppArgs
      if args.size == 2 then some args[0]! else none
    else if n == ``LeanIn.Async.Completion then
      some (mkConst ``IO.Error)
    else none
  | none => none

/-- The machine's result type `R` of a compiled machine's `run`, read from its own completion parameter
type `LeanIn.Async.CompletionOf ε R` — the same `R` the sibling spawn's cell element wraps. -/
private meta def machineRunResultTypeOf? (env : Environment) (decl : Name) : Option Lean.Expr := do
  let some info := env.find? decl | none
  match lastParamType info.type with
  | some t =>
    match t.getAppFn.constName? with
    | some n =>
      if n == ``LeanIn.Async.CompletionOf then
        let args := t.getAppArgs
        if args.size == 2 then some args[1]! else none
      else none
    | none => none
  | none => none

/-- Internal term syntax the machine compiler emits for a `timeout` over a machine call: the elaborator
reads the machine's result `R` — the second argument of the `run`'s own completion parameter type
`LeanIn.Async.CompletionOf ε R` — so the race's bound result and the body's completion record carry the
exact type without an annotation at the surface. -/
syntax (name := machineRunResultType) "%machineRunResult" ident : term

@[term_elab machineRunResultType]
meta def elabMachineRunResultType : Lean.Elab.Term.TermElab := fun stx _ => do
  let name := stx[1].getId.eraseMacroScopes
  let env ← getEnv
  let decl := if env.contains name then name else mkPrivateName env name
  unless LeanIn.Async.machineAttr.hasTag env decl do
    throwError s!"internal: `{decl}` is not the run of a compiled machine"
  let some resTy := machineRunResultTypeOf? env decl
    | throwError s!"internal: the machine call `{decl}` does not end in a completion parameter \
        `LeanIn.Async.CompletionOf ε R`"
  pure resTy

/-- The effect an `await` runs, classified so the generator knows its resume shape and result type. -/
private inductive Eff where
  | recv (conn : Term) (size : Option Term)  -- `Io.recvRaw c [sz]` → `some` ByteArray continues / `none` closes
  | stallRead (conn : Term) (deadline : Term) (size : Term)  -- `Io.recvStallRaw c d sz` → the same race, swept
  | recvTimeout (conn : Term) (sched : Term) (deadline : Term) (size : Term)  -- `Io.recvTimeoutRaw c sched d sz` → `Option (Option ByteArray)`
  | sleep (sched : Term) (deadline : Term)  -- `Io.sleepRaw sched d` → `Unit`
  | runVM (m : Term)            -- `VM.runAsync m` → the machine's result (spawn + await a sub-computation)
  | awaitOp (push : Term) (op : Term)  -- `Async.awaitOp push op` / `Async.Machine.awaitOp push op` → the pending computation's result
  | pinnedRecvWithOp (push : Term) (pc : Term) (clock : Term) (controls : Term)  -- awaited `PinnedConn.recvWith?` on the carried connection in a pinned body → the awaited outcome
  | pinnedRecvAsyncOp (push : Term) (pc : Term) (size : Term)  -- awaited `PinnedConn.recvAsync` on the carried connection in a pinned body → the awaited outcome
  | chanRecvOp (push : Term) (ch : Term) (elem? : Option Term)  -- awaited `Channel.recv ch`, with α when ch's parameter type names it
  | chanSendOp (push : Term) (ch : Term) (v : Term)  -- awaited `Channel.send ch v` → `SendResult`
  | mutexLockOp (push : Term) (m : Term)  -- awaited `Mutex.lock m` → `Unit`
  | semaphoreAcquireOp (push : Term) (s : Term)  -- awaited `Semaphore.acquire s` → `Unit`
  | selectOp (push : Term) (arm : Term) (arms : Term)  -- awaited `Runtime.select arm arms` → `ρ`
  | runMachine (fn : Term) (args : List Term)  -- a callback-style `Foo.run a b …` → the callee's callback payload
  | runMachineResult (callee : Name) (withAbort : Name) (args : List Term)  -- a result machine's resolved `run` and generated `runWithAbort`
  | spawn (push : Term) (withAbort : Name) (awaitWithAbort : Name) (args : List Term) (res : Term)  -- `Foo.spawn push a …` → its with-abort runner, spawn-await-with-abort runner and completion cell element
  | spawnAwait (push : Term) (withAbort : Name) (args : List Term) (res : Term)  -- `Foo.spawnAwait push a …` → its with-abort runner and the result `R`
  | timerRaw (push : Term) (clock : Term) (d : Term) (cancel : Term) (cell : Term) (v : Term)  -- `LeanIn.Runtime.timerRaw push clock d cancel cell v` → the retirement action (`IO Unit`; in-step)
  | timeout (push : Term) (clock : Term) (d : Term) (body : Eff) (elem? : Option Term)  -- `LeanIn.Runtime.timeoutRaw push clock d body` → the race result `Option α` (α from the body's mapping, when known)
  | join (h : Term)             -- `RawCell.await h` → the cell's value
  | newCell                     -- `RawCell.new` → a fresh completion cell
  | resolve (cell : Term) (v : Term)  -- `RawCell.resolve cell v` → first-wins resolution
  | select (h0 : Term) (h1 : Term)  -- `VM.selectRaw h0 h1` → the winning index and value
  | accept (l : Term) (push : Term)  -- `Io.acceptRaw l push` → the accepted connection (or an error)
  | sendAll (conn : Term) (data : Term)
  | send (conn : Term) (data : Term)
  | close (conn : Term)
  | opRead (ops : Term) (duration : Term) (maxBytes : Term)  -- `Async.Op.read ops d n` → `Op.ReadResult`
  | opSend (ops : Term) (data : Term)                        -- `Async.Op.send ops d`
  | opSendAll (ops : Term) (data : Term)                     -- `Async.Op.sendAll ops d`
  | opClose (ops : Term)                                     -- `Async.Op.close ops`
  | callback (name : Name) (resTy : Term) (captures : List (Name × Term))  -- `await (callback <name>)` → direct call of the callback's run
  | unknown

/-- The `unknown` effect inhabits `Eff`, so the recursive classifier can be a `partial` definition. -/
private instance : Inhabited Eff := ⟨.unknown⟩

/-- Strip a `Term.paren` wrapper: `(e)` becomes `e`. -/
private meta partial def unparen (s : Syntax) : Syntax :=
  if s.getKind == `Lean.Parser.Term.paren && s.getArgs.size ≥ 2 then unparen s[1]! else s

/-- The global name an identifier resolves to in the current scope, when it resolves uniquely and plainly
(no projection field list) to a declaration in the environment. -/
private meta def resolveGlobalUnique? (ctx : Ctx) (fn : Ident) : MacroM (Option Name) := do
  let cs ← match fn.raw with
    | .ident _ _ n pre =>
      let pre := pre.filterMap fun
        | .decl n [] => some n
        | _          => none
      if !pre.isEmpty then pure pre
      else do
        let cs ← Lean.Macro.resolveGlobalName n.eraseMacroScopes
        pure (cs.filterMap fun (n, fields) => if fields.isEmpty then some n else none)
    | _ => pure []
  match cs with
  | [n] => pure (if ctx.env.contains n then some n else none)
  | _ => pure none

/-- The element type `α` of a channel operand when the operand is an identifier whose declared threaded
parameter type is the Sync `Channel` constant applied to one type argument. -/
private meta def channelElemType? (ctx : Ctx) (operand : Syntax) : MacroM (Option Term) := do
  match unparen operand with
  | .ident _ _ n _ =>
    let nm := n.eraseMacroScopes
    let some (_, ty) := ctx.paramTys.find? (fun (p, _) => p.eraseMacroScopes == nm)
      | return none
    match unparen ty.raw with
    | `($fn:ident $args*) =>
      if args.size != 1 then return none
      match ← resolveGlobalUnique? ctx fn with
      | some resolved =>
        if resolved == `LeanIn.Task.Sync.Channel then pure (some ⟨args[0]!⟩) else pure none
      | none => pure none
    | _ => pure none
  | _ => pure none

/-- Classify `op` in an awaited `awaitOp push op` when it is a channel or sync operation whose ready
path can be attempted in-step. The operands are extracted so the generated step binds each of them once;
only the operation's identity and operands are learned, and the operand resolution stays inside the
existing generic `$fn:ident $args*` path rather than adding a classifier-recognized pattern. -/
private meta def classifyChannelOp (ctx : Ctx) (push : Syntax) (op : Syntax) : MacroM (Option Eff) := do
  match unparen op with
  | `($fn:ident $args*) =>
    match ← resolveGlobalUnique? ctx fn with
    | some resolved =>
      if resolved == `LeanIn.Task.Sync.Channel.recv then
        if args.size != 1 then
          Macro.throwError s!"async: the awaited channel receive `{resolved}` takes 1 argument, but {args.size} were supplied"
        let elem? ← channelElemType? ctx args[0]!
        pure (some (.chanRecvOp ⟨push⟩ ⟨args[0]!⟩ elem?))
      else if resolved == `LeanIn.Task.Sync.Channel.send then
        if args.size != 2 then
          Macro.throwError s!"async: the awaited channel send `{resolved}` takes 2 arguments, but {args.size} were supplied"
        pure (some (.chanSendOp ⟨push⟩ ⟨args[0]!⟩ ⟨args[1]!⟩))
      else if resolved == `LeanIn.Task.Sync.Mutex.lock then
        if args.size != 1 then
          Macro.throwError s!"async: the awaited mutex lock `{resolved}` takes 1 argument, but {args.size} were supplied"
        pure (some (.mutexLockOp ⟨push⟩ ⟨args[0]!⟩))
      else if resolved == `LeanIn.Task.Sync.Semaphore.acquire then
        if args.size != 1 then
          Macro.throwError s!"async: the awaited semaphore acquire `{resolved}` takes 1 argument, but {args.size} were supplied"
        pure (some (.semaphoreAcquireOp ⟨push⟩ ⟨args[0]!⟩))
      else if resolved == `LeanIn.Runtime.select then
        if args.size != 2 then
          Macro.throwError s!"async: the awaited select `{resolved}` takes 2 arguments, but {args.size} were supplied"
        pure (some (.selectOp ⟨push⟩ ⟨args[0]!⟩ ⟨args[1]!⟩))
      else pure none
    | none => pure none
  | _ => pure none

/-- Whether an operand is written as the carried connection parameter's identifier (parentheses
stripped, macro scopes erased) — the only connection spelling the eager pinned-receive lowering
recognizes. -/
private meta def isCarriedConnOperand (ctx : Ctx) (s : Syntax) : Bool :=
  match unparen s with
  | .ident _ _ n _ => n.eraseMacroScopes == ctx.conn.eraseMacroScopes
  | _ => false

/-- Classify the awaited pinned receive shape inside a pinned body: an `awaitOp` operand that is an
application resolving to `LeanIn.Runtime.PinnedConn.recvWith?` or
`LeanIn.Runtime.PinnedConn.recvAsync`, whose first operand is written as the carried connection identifier
`ctx.conn` (parentheses stripped), with the receive's declared arity (`recvWith?` with two operands supplies
the default `PinnedRecvControls`, `recvAsync` with one supplies the default size). The lowering recognizes
only that application; a stored or aliased op operand, a different or aliased connection operand, an ascribed
term, another arity or a non-pinned body keeps the existing generic `awaitOp` lowering unchanged. This is an
internal lowering exception only: no classifier table pattern, public declaration or awaitability row is
added, and the emitted helper's fallback preserves stop, fresh-token, closed-abort, buffer-lifetime and
no-loss semantics through the existing route path. -/
private meta def classifyPinnedRecvOp (ctx : Ctx) (push : Syntax) (op : Syntax) : MacroM (Option Eff) := do
  if !ctx.pinnedBody then return none
  match unparen op with
  | `($fn:ident $args*) =>
    match ← resolveGlobalUnique? ctx fn with
    | some resolved =>
      if resolved == `LeanIn.Runtime.PinnedConn.recvWith? then
        match args.toList with
        | [pc, clock] =>
          if isCarriedConnOperand ctx pc then
            let controls ← `(({} : LeanIn.Runtime.PinnedRecvControls))
            pure (some (.pinnedRecvWithOp ⟨push⟩ ⟨pc⟩ ⟨clock⟩ ⟨controls⟩))
          else pure none
        | [pc, clock, controls] =>
          if isCarriedConnOperand ctx pc then
            pure (some (.pinnedRecvWithOp ⟨push⟩ ⟨pc⟩ ⟨clock⟩ ⟨controls⟩))
          else pure none
        | _ => pure none
      else if resolved == `LeanIn.Runtime.PinnedConn.recvAsync then
        match args.toList with
        | [pc] =>
          if isCarriedConnOperand ctx pc then
            let size ← `((65536 : UInt64))
            pure (some (.pinnedRecvAsyncOp ⟨push⟩ ⟨pc⟩ ⟨size⟩))
          else pure none
        | [pc, size] =>
          if isCarriedConnOperand ctx pc then
            pure (some (.pinnedRecvAsyncOp ⟨push⟩ ⟨pc⟩ ⟨size⟩))
          else pure none
        | _ => pure none
      else pure none
    | none => pure none
  | _ => pure none

/-- The name an effect is known by, for a diagnostic that must name the effect it saw. -/
private meta def effLabel : Eff → String
  | .recv .. => "recvRaw"
  | .stallRead .. => "recvStallRaw"
  | .recvTimeout .. => "recvTimeoutRaw"
  | .sleep .. => "sleepRaw"
  | .runVM .. => "runAsync"
  | .awaitOp .. => "awaitOp"
  | .pinnedRecvWithOp .. => "pinned recvWith?"
  | .pinnedRecvAsyncOp .. => "pinned recvAsync"
  | .chanRecvOp .. => "channel recv"
  | .chanSendOp .. => "channel send"
  | .mutexLockOp .. => "mutex lock"
  | .semaphoreAcquireOp .. => "semaphore acquire"
  | .selectOp .. => "select"
  | .runMachine .. | .runMachineResult .. => "a machine call"
  | .spawn .. => "spawn"
  | .spawnAwait .. => "spawnAwait"
  | .timerRaw .. => "timerRaw"
  | .timeout .. => "timeout"
  | .join .. => "RawCell.await"
  | .newCell => "RawCell.new"
  | .resolve .. => "RawCell.resolve"
  | .select .. => "selectRaw"
  | .accept .. => "acceptRaw"
  | .sendAll .. => "sendAllRaw"
  | .send .. => "sendRaw"
  | .close .. => "closeRaw"
  | .opRead .. => "Op.read"
  | .opSend .. => "Op.send"
  | .opSendAll .. => "Op.sendAll"
  | .opClose .. => "Op.close"
  | .callback .. => "callback"
  | .unknown => "unknown"

/-- Whether a classified effect is a Tier-1 `timeout` body: the shapes whose completion redirection is
mechanical, so the plain completion form can be handed to `deadlineCell`'s `start`. The value-shaping
suspend policies (`recvRaw`'s end-of-stream close, `sendRaw`/`sendAllRaw`'s failure policy, the `Op.*`
interface forms) are not Tier-1 in this cut — the compositional route (a runner machine that performs the
suspension under its full policy and resolves a staged cell, raced against a `timerRaw` arm) covers them. -/
private meta def timeoutBodyTier1? : Eff → Bool
  | .runMachine .. | .runMachineResult .. | .spawnAwait .. => true
  | .awaitOp .. | .pinnedRecvWithOp .. | .pinnedRecvAsyncOp .. | .chanRecvOp .. | .chanSendOp .. => true
  | .mutexLockOp .. | .semaphoreAcquireOp .. | .selectOp .. => true
  | .sleep .. | .join .. => true
  | _ => false

/-- The race's element type `α` a Tier-1 `timeout` body delivers to `start`'s completion, when the
classifier can read it off the body — the bound value is `Option α`, and an ascription still wins. A
continuation-form machine call's payload type and a plain `awaitOp`'s result type are unknown here, and a
`RawCell.await` body's element is read off an in-scope typed spawn cell at bind time. -/
private meta def timeoutBodyElemType? (ctx : Ctx) (body : Eff) : MacroM (Option Term) := do
  match body with
  | .runMachineResult callee _ _ =>
    some <$> `(Except $(ctx.raiseTy) (%machineRunResult $(mkIdent callee)))
  | .spawnAwait _ _ _ res => some <$> `(Except $(ctx.raiseTy) $res)
  | .sleep .. => some <$> `(Unit)
  | .chanRecvOp _ _ (some elem) => some <$> `(LeanIn.Task.Sync.RecvResult $elem)
  | .chanSendOp .. => some <$> `(LeanIn.Task.Sync.SendResult)
  | .mutexLockOp .. | .semaphoreAcquireOp .. => some <$> `(Unit)
  | _ => pure none

private meta partial def classify (ctx : Ctx) (e : Syntax) : MacroM Eff :=
  match unparen e with
  -- The runtime-neutral operations: the generic machine names these, and the interface it receives implements
  -- them. Each is lowered to the same call with the generated continuation appended.
  | `(LeanIn.Async.Op.read $ops $d $n) => pure (.opRead ⟨ops⟩ ⟨d⟩ ⟨n⟩)
  | `(LeanIn.Async.Op.send $ops $d) => pure (.opSend ⟨ops⟩ ⟨d⟩)
  | `(LeanIn.Async.Op.sendAll $ops $d) => pure (.opSendAll ⟨ops⟩ ⟨d⟩)
  | `(LeanIn.Async.Op.close $ops) => pure (.opClose ⟨ops⟩)
  -- A callback invocation declared in the same `async def`: the callback's machine family is called directly
  -- with the caller's continuation and fail channel, never through a `CompletionOf` cell.
  | `(callback $ids:ident*) => do
    match ids.toList with
    | [cb] =>
      let nm := cb.getId.eraseMacroScopes
      match ctx.callbacks.find? (fun sig => sig.name == nm) with
      | some sig => pure (.callback nm sig.resTy sig.captures)
      | none =>
        Macro.throwError s!"async: unknown callback `{nm}` — no `callback {nm}` declaration in this `async def`"
    | ids =>
      let given := String.intercalate " " (ids.map fun i => i.getId.toString)
      Macro.throwError s!"async: callback invocation `callback {given}` takes no arguments — await `(callback <name>)` only; captures are implicit parameters"
  -- The awaiting forms for a pending computation owned by another package. Both spellings lower to the
  -- backend-neutral `Machine.awaitOp` on a `Machine.ContextRoute.mk __asyncLocal push` route value: the
  -- `Awaitable` instance for the route and computation chooses the backend (with the compatibility fallback),
  -- so a body written with either name runs on the LeanIn executor or on `Std.Async`. The resume
  -- value is the computation's own result type: for a channel receive or send the classifier learns it from
  -- the operation, and for any other computation it is unknown unless a field it binds is ascribed.
  | `(LeanIn.Async.Machine.awaitOp $push $op) => do
    match ← classifyChannelOp ctx push op with
    | some eff => pure eff
    | none =>
      match ← classifyPinnedRecvOp ctx push op with
      | some eff => pure eff
      | none => pure (.awaitOp ⟨push⟩ ⟨op⟩)
  | `(LeanIn.Async.awaitOp $push $op) => do
    match ← classifyChannelOp ctx push op with
    | some eff => pure eff
    | none =>
      match ← classifyPinnedRecvOp ctx push op with
      | some eff => pure eff
      | none => pure (.awaitOp ⟨push⟩ ⟨op⟩)
  | `(LeanIn.Runtime.Io.recvStallRaw $c $d $z) => pure (.stallRead ⟨c⟩ ⟨d⟩ ⟨z⟩)
  | `(LeanIn.Runtime.Io.recvTimeoutRaw $c $s $d $z) => pure (.recvTimeout ⟨c⟩ ⟨s⟩ ⟨d⟩ ⟨z⟩)
  | `(LeanIn.Runtime.Io.sleepRaw $s $d) => pure (.sleep ⟨s⟩ ⟨d⟩)
  | `(LeanIn.Runtime.VM.runAsync $m) => pure (.runVM ⟨m⟩)
  | `(LeanIn.Runtime.selectRaw $a $b) => pure (.select ⟨a⟩ ⟨b⟩)
  | `(LeanIn.Runtime.Io.acceptRaw $l $push) => pure (.accept ⟨l⟩ ⟨push⟩)
  | `(LeanIn.Runtime.RawCell.await $h) => pure (.join ⟨h⟩)
  | `(LeanIn.Runtime.RawCell.new) => pure .newCell
  | `(LeanIn.Runtime.RawCell.resolve $cell $v) => pure (.resolve ⟨cell⟩ ⟨v⟩)
  | `(LeanIn.Runtime.Io.recvRaw $c $z) => pure (.recv ⟨c⟩ (some ⟨z⟩))
  | `(LeanIn.Runtime.Io.recvRaw $c) => pure (.recv ⟨c⟩ none)
  | `(LeanIn.Runtime.Io.sendAllRaw $c $d) => pure (.sendAll ⟨c⟩ ⟨d⟩)
  | `(LeanIn.Runtime.Io.sendRaw $c $d) => pure (.send ⟨c⟩ ⟨d⟩)
  | `(LeanIn.Runtime.Io.closeRaw $c) => pure (.close ⟨c⟩)
  -- The first-class timer: arm a one-shot timer that resolves `cell` with `v` at the deadline, first-wins,
  -- and bind its retirement action (`IO Unit`) — an in-step effect like `newCell`/`resolve`, not a suspension.
  | `(LeanIn.Runtime.timerRaw $push $clock $d $cancel $cell $v) =>
    pure (.timerRaw ⟨push⟩ ⟨clock⟩ ⟨d⟩ ⟨cancel⟩ ⟨cell⟩ ⟨v⟩)
  -- The deadline race: bound a Tier-1 suspension against a deadline through one first-wins cell. The body
  -- is classified by this classifier; a Tier-1 body lowers to its plain completion form (`deadlineCell`
  -- itself delivers both arms' resolutions executor-side), and anything else is refused with the effect
  -- named and the compositional route.
  | `(LeanIn.Runtime.timeoutRaw $push $clock $d $body) => do
    let bodyEff ← classify ctx body
    unless timeoutBodyTier1? bodyEff do
      Macro.throwError s!"async: the `timeout` body classifies to `{effLabel bodyEff}`, which is not a Tier-1 \
        suspension in this cut — a `timeout` bounds a machine call, a spawn-await, an `awaitOp`/channel \
        operation, a `sleepRaw`, or a `RawCell.await`; stage the suspension's result in a `RawCell` and race \
        that cell against a `timerRaw` arm (the machine-form select idiom), or spawn a runner machine that \
        performs the suspension under its full policy and resolves a staged cell"
    let elem? ← timeoutBodyElemType? ctx bodyEff
    pure (.timeout ⟨push⟩ ⟨clock⟩ ⟨d⟩ bodyEff elem?)
  -- A machine call: any `*.run` application — but only a machine's: the name must resolve to a declaration
  -- beside a generated `.St`, its ordinary arguments must be complete (the continuation is the one
  -- parameter the generator fills, last), and that last parameter must be a function.
  | `($fn:ident $args*) =>
    if fn.getId.getString! == "run" then do
      let candidates := [ctx.ns ++ fn.getId, fn.getId]
      match (candidates.map (declaredName ctx.env)).find? ctx.env.contains with
      | none =>
        Macro.throwError s!"async: unknown machine run `{fn.getId}` — neither `{candidates[0]!}` nor `{candidates[1]!}` exists"
      | some resolved =>
        -- Provenance, not shape: the tag `async` itself marks every `run` it generates. A
        -- hand-written `Foo.run` beside any `Foo.St` is rejected; `VM.run` is rejected.
        unless LeanIn.Async.machineAttr.hasTag ctx.env resolved do
          Macro.throwError s!"async: `{resolved}` is not the `run` of a compiled machine (it is not tagged with `machineAttr`) — a machine call awaits the `run` of a machine compiled by `async`"
        let some info := ctx.env.find? resolved
          | Macro.throwError s!"async: internal: `{resolved}` exists and does not"
        let (pis, lastIsFn) := piShape info.type
        if lastIsFn then
          unless args.size + 1 == pis do
            Macro.throwError s!"async: the machine call `{resolved}` takes {pis - 1} ordinary arguments before its continuation, but {args.size} were supplied"
          -- Callback-style machine call: a tagged generated `run` ends in `CompletionOf` (classified as
          -- `runMachineResult`), so a callback-shaped call keeps its plain continuation argument.
          pure (.runMachine fn args.toList)
        else
          match lastParamType info.type with
          | some t =>
            if isCompletionType t then
              unless args.size + 1 == pis do
                Macro.throwError s!"async: the machine call `{resolved}` takes {pis - 1} ordinary arguments before its completion, but {args.size} were supplied"
              let some machine := dropLastComponent? resolved
                | Macro.throwError s!"async: internal: `{resolved}` has no machine name to derive `runWithAbort` from"
              let withAbort := declaredName ctx.env (machine ++ `runWithAbort)
              unless ctx.env.contains withAbort do
                Macro.throwError s!"async: internal: the compiled machine `{resolved}` has no generated `runWithAbort`"
              pure (.runMachineResult resolved withAbort args.toList)
            else
              Macro.throwError s!"async: the machine call `{resolved}` does not end in a continuation or completion parameter — a callable machine declares one last"
          | none => Macro.throwError s!"async: the machine call `{resolved}` has no parameters"
    else if fn.getId.getString! == "spawn" then do
      -- A spawned machine: the generator emits `Foo.spawn` beside every callable `Foo.run`, so the surface
      -- exists exactly where the sibling `run` is tagged. The first argument is the executor's push.
      let candidates := [ctx.ns ++ fn.getId, fn.getId]
      match (candidates.map (declaredName ctx.env)).find? ctx.env.contains with
      | none =>
        Macro.throwError s!"async: unknown spawn `{fn.getId}` — a machine's spawn is generated beside its tagged `run`, and nothing named either candidate exists"
      | some resolved =>
        -- Provenance only: the tag is written by the generator beside its own `run`, so a hand-written
        -- `Foo.spawn` is rejected even when a compiled `Foo.run` exists.
        unless LeanIn.Async.spawnAttr.hasTag ctx.env resolved do
          Macro.throwError s!"async: `{resolved}` is not the spawn of a compiled machine (it is not tagged with `spawnAttr`) — a spawn is generated by `async` beside the `run` it spawns"
        let some info := ctx.env.find? resolved
          | Macro.throwError s!"async: internal: `{resolved}` exists and does not"
        let (pis, _) := piShape info.type
        unless args.size == pis do
          Macro.throwError s!"async: the spawn `{resolved}` takes {pis} arguments (the push, the connection, then the machine's own), but {args.size} were supplied"
        let some _ := spawnResultTypeOf? ctx.env resolved
          | Macro.throwError s!"async: the spawn `{resolved}` does not return \
              `IO (LeanIn.Runtime.RawCell (Except ε R))`"
        let some machine := dropLastComponent? resolved
          | Macro.throwError s!"async: internal: `{resolved}` has no machine name to derive `spawnWithAbort` from"
        let withAbort := declaredName ctx.env (machine ++ `spawnWithAbort)
        unless ctx.env.contains withAbort do
          Macro.throwError s!"async: internal: the compiled machine `{resolved}` has no generated `spawnWithAbort`"
        let awaitWithAbort := declaredName ctx.env (machine ++ `spawnAwaitWithAbort)
        unless ctx.env.contains awaitWithAbort do
          Macro.throwError s!"async: internal: the compiled machine `{resolved}` has no generated `spawnAwaitWithAbort`"
        let res ← `(%spawnResultType $(mkIdent resolved))
        pure (.spawn ⟨args[0]!⟩ withAbort awaitWithAbort (List.drop 1 args.toList) res)
    else if fn.getId.getString! == "spawnAwait" then do
      -- A spawn-awaited machine: the generator emits `Foo.spawnAwait` beside every callable `Foo.run`
      -- next to its `spawn`, so the surface exists exactly where the sibling `spawn` is tagged. The
      -- first argument is the executor's push; the completion is the one parameter the generator fills,
      -- last, with the caller's own continuation.
      let candidates := [ctx.ns ++ fn.getId, fn.getId]
      match (candidates.map (declaredName ctx.env)).find? ctx.env.contains with
      | none =>
        Macro.throwError s!"async: unknown spawn-await `{fn.getId}` — a machine's spawnAwait is generated beside its tagged `run`, and nothing named either candidate exists"
      | some resolved =>
        -- Provenance only: the tag is written by the generator beside its own `run`, so a hand-written
        -- `Foo.spawnAwait` is rejected even when a compiled `Foo.run` exists.
        unless LeanIn.Async.spawnAttr.hasTag ctx.env resolved do
          Macro.throwError s!"async: `{resolved}` is not the spawn-await of a compiled machine (it is not tagged with `spawnAttr`) — a spawn-await is generated by `async` beside the `run` it spawns"
        let some info := ctx.env.find? resolved
          | Macro.throwError s!"async: internal: `{resolved}` exists and does not"
        let (pis, _) := piShape info.type
        unless args.size + 1 == pis do
          Macro.throwError s!"async: the spawn-await `{resolved}` takes {pis - 1} arguments before its completion, but {args.size} were supplied"
        -- The machine's result type `R`, read off the sibling spawn's own
        -- `IO (LeanIn.Runtime.RawCell (Except ε R))` type.
        let some _ := spawnAwaitResultTypeOf? ctx.env resolved
          | Macro.throwError s!"async: the spawn-await `{resolved}` cannot read its machine's result type — the sibling spawn beside it does not return \
              `IO (LeanIn.Runtime.RawCell (Except ε R))`"
        let some machine := dropLastComponent? resolved
          | Macro.throwError s!"async: internal: `{resolved}` has no machine name to derive `spawnAwaitWithAbort` from"
        let withAbort := declaredName ctx.env (machine ++ `spawnAwaitWithAbort)
        unless ctx.env.contains withAbort do
          Macro.throwError s!"async: internal: the compiled machine `{resolved}` has no generated `spawnAwaitWithAbort`"
        let res ← `(%spawnAwaitResult $(mkIdent resolved))
        pure (.spawnAwait ⟨args[0]!⟩ withAbort (List.drop 1 args.toList) res)
    else pure .unknown
  | _ => pure .unknown

/-- The `(callee, callee raise type)` pairs of the machine-call awaits in a body term that end in a
completion, for the one-raise-type-per-family boundary check. -/
private meta partial def machineCallCheckTerm (ctx : Ctx) (e : Syntax) :
    MacroM (List (Name × Expr)) := do
  match unparen e with
  | `(LeanIn.Runtime.timeoutRaw $_push $_clock $_d $body) =>
    -- The one-raise-type-per-family boundary reaches through a `timeout`: the body's machine-call
    -- awaits carry the same check as the awaits themselves.
    machineCallCheckTerm ctx body
  | `($fn:ident $args*) =>
    let _ := args
    if fn.getId.getString! == "run" then
      let candidates := [ctx.ns ++ fn.getId, fn.getId]
      match (candidates.map (declaredName ctx.env)).find? ctx.env.contains with
      | some resolved =>
        if LeanIn.Async.machineAttr.hasTag ctx.env resolved then
          match ctx.env.find? resolved with
          | some info =>
            match lastParamType info.type with
            | some t =>
              match completionRaiseType? t with
              | some calleeRaise => pure [(resolved, calleeRaise)]
              | none => pure []
            | none => pure []
          | none => pure []
        else pure []
      | none => pure []
    else if fn.getId.getString! == "spawnAwait" then
      -- The same cross-family boundary a machine-call await carries, learned from the spawn-await's own
      -- completion parameter: the callee's raise type must be the caller's, one per machine family.
      let _ := args
      let candidates := [ctx.ns ++ fn.getId, fn.getId]
      match (candidates.map (declaredName ctx.env)).find? ctx.env.contains with
      | some resolved =>
        if LeanIn.Async.spawnAttr.hasTag ctx.env resolved then
          match ctx.env.find? resolved with
          | some info =>
            match lastParamType info.type with
            | some t =>
              match completionRaiseType? t with
              | some calleeRaise => pure [(resolved, calleeRaise)]
              | none => pure []
            | none => pure []
          | none => pure []
        else pure []
      | none => pure []
    else pure []
  | _ => pure []

mutual
/-- The machine-call checks carried by a list of items (control flow recurses). -/
private meta partial def machineCallChecks (ctx : Ctx) (items : List Item) :
    MacroM (List (Name × Expr)) := do
  let lists ← items.mapM (machineCallCheckItem ctx)
  pure lists.flatten

private meta partial def machineCallCheckItem (ctx : Ctx) (it : Item) :
    MacroM (List (Name × Expr)) := do
  match it with
  | .await _ _ e => machineCallCheckTerm ctx e
  | .if_ _ t e => do pure ((← machineCallChecks ctx t) ++ (← machineCallChecks ctx e))
  | .match_ _ arms => do
    let lists ← arms.mapM (fun (_, b) => machineCallChecks ctx b)
    pure lists.flatten
  | .while_ _ b => machineCallChecks ctx b
  | .for_ _ _ b => machineCallChecks ctx b
  | .doTry b _ h => do pure ((← machineCallChecks ctx b) ++ (← machineCallChecks ctx h))
  | .finally b => machineCallChecks ctx b
  | _ => pure []
end

/-- A parsed top-level callback declaration inside an `async def` body. -/
private structure CallbackDecl where
  name : Name
  resTy : Term
  body : List Item

/-- Split the top-level callback declarations out of the body's item sequence; they emit no runtime
statement in the enclosing machine. -/
private meta partial def splitCallbacks (items : List Item) : List CallbackDecl × List Item :=
  match items with
  | [] => ([], [])
  | (.callback n ty b) :: rest =>
    let (cbs, restItems) := splitCallbacks rest
    ({ name := n, resTy := ty, body := b } :: cbs, restItems)
  | it :: rest =>
    let (cbs, restItems) := splitCallbacks rest
    (cbs, it :: restItems)

/-- A parsed top-level finalizer declaration inside an `async def` body. -/
private structure FinallyDecl where
  body : List Item

/-- Split the top-level finalizer declarations out of the body's item sequence; they emit no runtime
statement in the enclosing machine. -/
private meta partial def splitFinally (items : List Item) : List FinallyDecl × List Item :=
  match items with
  | [] => ([], [])
  | (.finally b) :: rest =>
    let (fs, restItems) := splitFinally rest
    ({ body := b } :: fs, restItems)
  | it :: rest =>
    let (fs, restItems) := splitFinally rest
    (fs, it :: restItems)

/-- The first callback declaration anywhere in an item tree (used to refuse nested declarations). -/
private meta partial def firstCallbackInItems (items : List Item) : Option Name :=
  match items with
  | [] => none
  | (.callback n _ _) :: _ => some n
  | it :: rest =>
    let here := match it with
      | .if_ _ t e => (firstCallbackInItems t).orElse (fun _ => firstCallbackInItems e)
      | .match_ _ arms =>
        arms.foldl (fun (acc : Option Name) (ab : Syntax × List Item) =>
          acc.orElse (fun _ => firstCallbackInItems ab.2)) (none : Option Name)
      | .while_ _ b => firstCallbackInItems b
      | .for_ _ _ b => firstCallbackInItems b
      | .doTry b _ h => (firstCallbackInItems b).orElse (fun _ => firstCallbackInItems h)
      | .finally b => firstCallbackInItems b
      | _ => none
    here.orElse (fun _ => firstCallbackInItems rest)

/-- The first nested `finally` declaration anywhere in an item tree (used to refuse non-top-level
finalizers). A top-level `.finally` node is itself found here so callers can reject it where it is not
allowed; the enclosing `async def` splits its top-level items before this check. -/
private meta partial def firstFinallyInItems (items : List Item) : Option Name :=
  match items with
  | [] => none
  | (.finally _) :: _ => some `finally
  | it :: rest =>
    let here := match it with
      | .if_ _ t e => (firstFinallyInItems t).orElse (fun _ => firstFinallyInItems e)
      | .match_ _ arms =>
        arms.foldl (fun (acc : Option Name) (ab : Syntax × List Item) =>
          acc.orElse (fun _ => firstFinallyInItems ab.2)) (none : Option Name)
      | .while_ _ b => firstFinallyInItems b
      | .for_ _ _ b => firstFinallyInItems b
      | .doTry b _ h => (firstFinallyInItems b).orElse (fun _ => firstFinallyInItems h)
      | .callback _ _ b => firstFinallyInItems b
      | _ => none
    here.orElse (fun _ => firstFinallyInItems rest)

/-- The names bound anywhere in an item tree (the enclosing declaration's local bindings, for refusing a
callback that captures a local and not an authored parameter). -/
private meta partial def boundNamesInItems (items : List Item) : List Name :=
  items.flatMap go
where
  go : Item → List Name
  | .pureBind pat _ _ => (patBoundNames pat).map (fun n => n.eraseMacroScopes)
  | .await (some b) _ _ => [b.eraseMacroScopes]
  | .if_ _ t e => boundNamesInItems t ++ boundNamesInItems e
  | .match_ _ arms =>
    arms.flatMap (fun (ab : Syntax × List Item) =>
      (patBoundNames (ab.1.getArg 1)).map (fun n => n.eraseMacroScopes) ++ boundNamesInItems ab.2)
  | .while_ _ b => boundNamesInItems b
  | .for_ x _ b => x.getId.eraseMacroScopes :: boundNamesInItems b
  | .doTry b pat h =>
    (match errPatName? pat with | some n => [n] | none => []) ++
      boundNamesInItems b ++ boundNamesInItems h
  | .callback _ _ _ => []
  | .finally _ => []
  | _ => []

/-- The free names of a term and the callback invocations it contains: every identifier not shadowed by a
callback-local binder, as its root name, and each callback invocation's name list. -/
private structure FreeInfo where
  names : List Name
  refs : List (List Name)
  deriving Inhabited

private meta def emptyFree : FreeInfo := { names := [], refs := [] }

private meta def mergeFree (a b : FreeInfo) : FreeInfo :=
  { names := a.names ++ b.names, refs := a.refs ++ b.refs }

private meta partial def freeInfoTerm (bound : List Name) (s : Syntax) : FreeInfo :=
  match callbackInvocationIds? s with
  | some ids =>
    { names := [], refs := [ids.map (fun i => i.getId.eraseMacroScopes)] }
  | none =>
    match s with
    | .ident _ _ n _ =>
      let n' := n.eraseMacroScopes
      let r := n'.getRoot
      if bound.contains n' || bound.contains r then emptyFree
      else { names := [r], refs := [] }
    | .node _ `Lean.Parser.Term.dotIdent _ => emptyFree
    | .node _ _ args =>
      args.toList.foldl (fun acc a => mergeFree acc (freeInfoTerm bound a)) emptyFree
    | _ => emptyFree

private meta partial def freeInfoItems (bound : List Name) (items : List Item) : FreeInfo :=
  match items with
  | [] => emptyFree
  | it :: rest =>
    let here := freeInfoItem bound it
    let bound' := match it with
      | .pureBind pat _ _ => bound ++ ((patBoundNames pat).map (fun n => n.eraseMacroScopes))
      | .await (some b) _ _ => bound ++ [b.eraseMacroScopes]
      | _ => bound
    mergeFree here (freeInfoItems bound' rest)
where
  freeInfoItem (bound : List Name) : Item → FreeInfo
  | .pureBind _ ty? e =>
    let tyFi := match ty? with
      | some t => freeInfoTerm bound t.raw
      | none => emptyFree
    mergeFree tyFi (freeInfoTerm bound e)
  | .pureStmt e => freeInfoTerm bound e
  | .await _ ty? e =>
    let tyFi := match ty? with
      | some t => freeInfoTerm bound t.raw
      | none => emptyFree
    mergeFree tyFi (freeInfoTerm bound e)
  | .if_ c t e =>
    mergeFree (freeInfoTerm bound c) (mergeFree (freeInfoItems bound t) (freeInfoItems bound e))
  | .match_ s arms =>
    let scrut := freeInfoTerm bound s
    let armFi := arms.foldl (fun (acc : FreeInfo) (ab : Syntax × List Item) =>
      let pb := (patBoundNames (ab.1.getArg 1)).map (fun n => n.eraseMacroScopes)
      mergeFree acc (freeInfoItems (bound ++ pb) ab.2)) (emptyFree : FreeInfo)
    mergeFree scrut armFi
  | .while_ c b => mergeFree (freeInfoTerm bound c) (freeInfoItems bound b)
  | .for_ x xs b =>
    mergeFree (freeInfoTerm bound xs)
      (freeInfoItems (bound ++ [x.getId.eraseMacroScopes]) b)
  | .doTry b pat h =>
    let hb := match errPatName? pat with
      | some n => bound ++ [n]
      | none => bound
    mergeFree (freeInfoItems bound b) (freeInfoItems hb h)
  | .return_ e => freeInfoTerm bound e
  | .throw_ e => freeInfoTerm bound e
  | .contStmt t => freeInfoTerm bound t.raw
  | .callback _ _ b => freeInfoItems bound b
  | .finally b => freeInfoItems bound b
  | _ => emptyFree

/-- Emit callbacks only after every callback they invoke, so each generated `step` sees the invoked
`run` in the environment. -/
private meta partial def callbackOrderAux (refs : List (Name × List Name)) (remaining : List Name)
    (done : List Name) (acc : List Name) : Option (List Name) :=
  match remaining with
  | [] => some acc
  | _ =>
    let ready := remaining.filter fun nm =>
      let deps := ((refs.find? (fun (n, _) => n == nm)).map (fun x => x.2)).getD []
      deps.all (fun d => done.contains d)
    if ready.isEmpty then none
    else
      let remaining' := remaining.filter (fun nm => !ready.contains nm)
      callbackOrderAux refs remaining' (done ++ ready) (acc ++ ready)

private meta def callbackOrder? (names : List Name) (refs : List (Name × List Name)) :
    Option (List Name) :=
  callbackOrderAux refs names [] []

private meta def addUniqueNames (xs ys : List Name) : List Name :=
  ys.foldl (fun acc y => if acc.contains y then acc else acc ++ [y]) xs

/-- Close each callback's capture set over the callbacks it invokes and the type dependencies of
captured parameters. -/
private meta partial def closeCallbackCaps (paramTypeDeps : Name → List Name)
    (refs : List (Name × List Name)) (caps : List (Name × List Name)) :
    List (Name × List Name) :=
  let next := caps.map fun (nm, cs) =>
    let refAdd :=
      (((refs.find? (fun (n, _) => n == nm)).map (fun x => x.2)).getD []).flatMap fun r =>
        match caps.find? (fun (n, _) => n == r) with
        | some x => x.2
        | none => []
    let typeAdd := cs.flatMap paramTypeDeps
    (nm, addUniqueNames cs (refAdd ++ typeAdd))
  if next == caps then caps else closeCallbackCaps paramTypeDeps refs next


/-- The callback invocations syntactically present in a list of items (one occurrence per lexical
`await (callback <name>)` site). -/
private meta partial def callbackUsesInItems (items : List Item) : List Name :=
  items.flatMap go
where
  go : Item → List Name
  | .await _ _ e =>
    match callbackInvocationIds? (unparen e) with
    | some [id] => [id.getId.eraseMacroScopes]
    | _ => []
  | .if_ _ t e => callbackUsesInItems t ++ callbackUsesInItems e
  | .match_ _ arms => arms.flatMap (fun (_, b) => callbackUsesInItems b)
  | .while_ _ b => callbackUsesInItems b
  | .for_ _ _ b => callbackUsesInItems b
  | .doTry b _ h => callbackUsesInItems b ++ callbackUsesInItems h
  | .finally b => callbackUsesInItems b
  | _ => []

/-- Whether an item tree contains a `recurse` jump that can reach state 0. -/
private meta partial def hasRecurse (items : List Item) : Bool :=
  items.any fun
    | .recurse => true
    | .if_ _ t e => hasRecurse t || hasRecurse e
    | .match_ _ arms => arms.any (fun (_, b) => hasRecurse b)
    | .while_ _ b => hasRecurse b
    | .for_ _ _ b => hasRecurse b
    | .doTry b _ h => hasRecurse b || hasRecurse h
    | .finally b => hasRecurse b
    | _ => false

/-- Whether an item tree contains `recurse` or `halt`, which keep a callback out of inlining. -/
private meta partial def hasUnsafeTerminator (items : List Item) : Bool :=
  items.any fun
    | .recurse => true
    | .halt => true
    | .if_ _ t e => hasUnsafeTerminator t || hasUnsafeTerminator e
    | .match_ _ arms => arms.any (fun (_, b) => hasUnsafeTerminator b)
    | .while_ _ b => hasUnsafeTerminator b
    | .for_ _ _ b => hasUnsafeTerminator b
    | .doTry b _ h => hasUnsafeTerminator b || hasUnsafeTerminator h
    | .finally b => hasUnsafeTerminator b
    | _ => false

/-- Every identifier appearing in a syntax tree (used to pick fresh compiler-owned aliases). -/
private meta partial def syntaxIdents (s : Syntax) (acc : List Name := []) : List Name :=
  match s with
  | .ident _ _ n _ =>
    let n' := n.eraseMacroScopes
    n' :: n'.getRoot :: acc
  | .node _ _ args => args.foldl (fun a x => syntaxIdents x a) acc
  | _ => acc

/-- Every identifier bound or mentioned in an item tree. -/
private meta partial def itemIdents : Item → List Name
  | .pureBind pat ty? e =>
    syntaxIdents pat ++ (ty?.map (fun t => syntaxIdents t.raw)).getD [] ++ syntaxIdents e
  | .pureStmt e => syntaxIdents e
  | .await bnd ty? e =>
    (bnd.toList.map (fun n => n.eraseMacroScopes)) ++
      (ty?.map (fun t => syntaxIdents t.raw)).getD [] ++ syntaxIdents e
  | .if_ c t e => syntaxIdents c ++ (t ++ e).flatMap itemIdents
  | .match_ s arms =>
    syntaxIdents s ++ arms.flatMap (fun (nd, b) =>
      syntaxIdents (nd.getArg 1) ++ b.flatMap itemIdents)
  | .while_ c b => syntaxIdents c ++ b.flatMap itemIdents
  | .for_ x xs b => x.getId.eraseMacroScopes :: syntaxIdents xs ++ b.flatMap itemIdents
  | .recurse | .halt | .break_ | .continue_ => []
  | .return_ e => syntaxIdents e
  | .throw_ e => syntaxIdents e
  | .doTry b pat h => b.flatMap itemIdents ++ syntaxIdents pat ++ h.flatMap itemIdents
  | .callback n ty b =>
    n.eraseMacroScopes :: syntaxIdents ty.raw ++ b.flatMap itemIdents
  | .finally b => b.flatMap itemIdents
  | .goto _ args => args
  | .contStmt t => syntaxIdents t.raw

/-- Rename identifiers according to a lexical mapping from authored/capture/local names to compiler-owned
names, preserving compound roots (`m.feed` renames with `m`) and leaving callback-invocation syntax intact. -/
private meta partial def renameSyntaxWith (mapping : List (Name × Name)) (s : Syntax) : Syntax :=
  match callbackInvocationIds? s with
  | some _ => s
  | none =>
    match s with
    | .ident info raw n pre =>
      let n' := n.eraseMacroScopes
      let root := n'.getRoot
      match mapping.find? (fun (o, _) => o.eraseMacroScopes == root) with
      | some (o, dst) =>
        let old := o.eraseMacroScopes
        let newName := if n' == old then dst else n'.replacePrefix old dst
        .ident info raw newName pre
      | none => s
    | .node _ `Lean.Parser.Term.dotIdent _ => s
    | .node info k args => .node info k (args.map (renameSyntaxWith mapping))
    | _ => s

private meta def renameTermWith (mapping : List (Name × Name)) (t : Term) : Term :=
  ⟨renameSyntaxWith mapping t.raw⟩

private abbrev CompileM := StateT (Nat × List GenState × Nat) MacroM

/-- Extend the scope with freshly bound names. A name already in scope (a shadowing pure bind) keeps its
existing binding — and its type; a genuinely new name is `.pureB` (its type inferred from use). -/
private meta def extendScope (scope : List (Name × Bind)) (names : List Name) : List (Name × Bind) :=
  names.foldl (fun sc x => if sc.any (fun (n, _) => n == x) then sc else sc ++ [(x, .pureB)]) scope

/-- As `extendScope`, but a genuinely new name takes binding `b` (an ascribed pure bind). -/
private meta def extendScopeB (scope : List (Name × Bind)) (names : List Name) (b : Bind) : List (Name × Bind) :=
  names.foldl (fun sc x => if sc.any (fun (n, _) => n == x) then sc else sc ++ [(x, b)]) scope

private meta def freshIdx : CompileM Nat := do
  let (n, ss, k) ← get
  set (n + 1, ss, k)
  pure n

private meta def addState (s : GenState) : CompileM Unit := do
  let (n, ss, k) ← get
  set (n, s :: ss, k)

/-- A fresh compiler-owned local name for alpha-renamed callback binders. -/
private meta def freshLocal : CompileM Name := do
  let (n, ss, k) ← get
  set (n, ss, k + 1)
  pure (Name.mkSimple s!"__leanInAsyncInl{k}")

/-- A fresh compiler-owned local avoiding every name the declaration already uses (and the fixed
internal names), so a generated operand binding cannot capture an authored or generated reference. -/
private meta partial def freshLocalAvoiding (taken : List Name) : CompileM Name := do
  let n ← freshLocal
  if taken.any (fun t => t.eraseMacroScopes == n.eraseMacroScopes) then
    freshLocalAvoiding taken
  else pure n

private meta def freshTermIdent (ctx : Ctx) : CompileM Ident :=
  mkIdent <$> freshLocalAvoiding ctx.sourceNames

/-- The alias identifier for an authored parameter/capture, when one was allocated. -/
private meta def paramAlias? (aliases : List (Name × Name)) (p : Name) : Option Name :=
  (aliases.find? (fun (o, _) => o.eraseMacroScopes == p.eraseMacroScopes)).map (·.2)

/-- Scope entries binding the fresh aliases for `fields`. -/
private meta def aliasScopeEntries (aliases : List (Name × Name))
    (fields : List (Name × Term)) : List (Name × Bind) :=
  fields.filterMap fun (p, ty) =>
    match paramAlias? aliases p with
    | some a => some (a, .typed ty)
    | none => none

/-- Parameter-type entries for the fresh aliases (used by field-type inference). -/
private meta def aliasParamEntries (aliases : List (Name × Name))
    (fields : List (Name × Term)) : List (Name × Term) :=
  fields.filterMap fun (p, ty) =>
    match paramAlias? aliases p with
    | some a => some (a, ty)
    | none => none

/-- The identifier an invocation passes for a captured authored parameter: the fresh alias bound at state
entry when the compilation wraps parameters, else the authored name (kept-emission compatibility). -/
private meta def captureArgIdent (ctx : Ctx) (p : Name) : Ident :=
  if ctx.wrapParams then
    match paramAlias? ctx.paramAliases p with
    | some a => mkIdent a
    | none => mkIdent p
  else mkIdent p
/-- Allocate a fresh compiler-owned alias name for each authored parameter, avoiding every identifier that
already appears in the declaration's items. -/
private meta partial def chooseParamAliasesAux (taken : List Name) (n : Nat)
    (params : List (Name × Term)) (acc : List (Name × Name)) (tys : List (Name × Term)) :
    List (Name × Name) × List (Name × Term) :=
  match params with
  | [] => (acc, tys)
  | (p, ty) :: rest =>
    let rec choose (i : Nat) : Name × Nat :=
      let cand := Name.mkSimple s!"__asyncParamAlias{i}"
      if taken.contains cand || acc.any (fun (_, a) => a == cand) then choose (i + 1)
      else (cand, i + 1)
    let (alias, next) := choose n
    let p' := p.eraseMacroScopes
    chooseParamAliasesAux taken next rest (acc ++ [(p', alias)]) (tys ++ [(p', ty)])

private meta def chooseParamAliases (taken : List Name) (params : List (Name × Term)) :
    List (Name × Name) × List (Name × Term) :=
  chooseParamAliasesAux taken 0 params [] []

/-- A fresh compiler-owned wrapper name derived from `base`, avoiding every identifier already in `taken`. -/
private meta def freshSyntheticName (taken : List Name) (base : String) : Name :=
  let cands := (List.range (taken.length + 1)).map fun i =>
    Name.mkSimple (if i == 0 then base else s!"{base}{i}")
  (cands.find? (fun n => !taken.contains n)).getD (Name.mkSimple base)

/-- The policy-inlined callbacks that can expand while compiling these items: direct inline invocations
plus their transitive inline callees. -/
private meta partial def inlineReachable (inlineNames : List Name)
    (bodies : List (Name × List Item)) (items : List Item) : List Name :=
  let direct := addUniqueNames [] ((callbackUsesInItems items).filter (fun n => inlineNames.contains n))
  let nested := direct.flatMap fun nm =>
    match bodies.find? (fun (n, _) => n == nm) with
    | some (_, b) => inlineReachable inlineNames bodies b
    | none => []
  addUniqueNames direct nested

/-- Wrap a compiled state body with fresh aliases for the authored parameters carried by that state's
fields, bound before any local shadowing in the body: `let __alias := p; body`. A parameter the state
does not carry has no alias binding. -/
private meta def wrapStateBody (ctx : Ctx) (fields : List (Name × Term)) (body : Term) : CompileM Term := do
  if !ctx.wrapParams then pure body
  else
    let mut t : Term := body
    for (p, _) in ctx.paramFields do
      if fields.any (fun (f, _) => f.eraseMacroScopes == p.eraseMacroScopes) then
        match paramAlias? ctx.paramAliases p with
        | some a =>
          let pId := mkIdent p.eraseMacroScopes
          let aId := mkIdent a
          t ← `(let $aId := $pId; $t)
        | none => pure ()
      else pure ()
    pure t

/-- Allocate fresh names for a list of binders, dropping duplicates/anonymous names. -/
private meta def freshBinderPairs (names : List Name) : CompileM (List (Name × Name)) := do
  let mut out : List (Name × Name) := []
  for nm in names do
    let old := nm.eraseMacroScopes
    if old.isAnonymous || old == `_ then pure ()
    else if out.any (fun (o, _) => o == old) then pure ()
    else
      let fresh ← freshLocal
      out := out ++ [(old, fresh)]
  pure out

/-- Alpha-rename a pattern's bound variables to fresh names; returns the rewritten pattern and the new
bindings (old -> fresh) for its scope. -/
private meta def alphaPattern (mapping : List (Name × Name)) (pat : Syntax) :
    CompileM (Syntax × List (Name × Name)) := do
  let pairs ← freshBinderPairs (patBoundNames pat)
  let pat' := renameSyntaxWith (pairs ++ mapping) pat
  pure (pat', pairs)

/-- Alpha-rename a match-arm pattern's bound variables. A bare identifier in a match pattern may be a
nullary constructor (`none`, `true`, `false`, custom constants) rather than a binder, so only names that
actually occur in the arm body and are not the built-in nullary constructors are renamed. -/
private meta def alphaMatchPattern (mapping : List (Name × Name)) (pat : Syntax)
    (body : List Item) : CompileM (Syntax × List (Name × Name)) := do
  let used := (body.flatMap itemIdents).map (fun n => n.eraseMacroScopes)
  let bound := (patBoundNames pat).filter fun nm =>
    let n' := nm.eraseMacroScopes
    (used.contains n' || used.contains n'.getRoot) &&
      !([`none, `true, `false, `nil].contains n')
  let pairs ← freshBinderPairs bound
  let pat' := renameSyntaxWith (pairs ++ mapping) pat
  pure (pat', pairs)

mutual
/-- Alpha-rename callback-local binders to fresh compiler-owned names and rewrite authored-parameter
references through `mapping`, lexically respecting shadowing. -/
private meta partial def alphaRenameItems (mapping : List (Name × Name)) (items : List Item) :
    CompileM (List Item) := do
  match items with
  | [] => pure []
  | it :: rest =>
    let (it', extra) ← alphaRenameItem mapping it
    let rest' ← alphaRenameItems (extra ++ mapping) rest
    pure (it' :: rest')

private meta partial def alphaRenameItem (mapping : List (Name × Name)) (it : Item) :
    CompileM (Item × List (Name × Name)) := do
  match it with
  | .pureBind pat ty? e =>
    let e' := renameSyntaxWith mapping e
    let ty?' := ty?.map (fun t => renameTermWith mapping t)
    let (pat', pairs) ← alphaPattern mapping pat
    pure (.pureBind pat' ty?' e', pairs)
  | .pureStmt e => pure (.pureStmt (renameSyntaxWith mapping e), [])
  | .await bnd ty? e =>
    let e' := renameSyntaxWith mapping e
    let ty?' := ty?.map (fun t => renameTermWith mapping t)
    let pairs ← match bnd with
      | none => pure []
      | some n => freshBinderPairs [n]
    let bnd' := match bnd, pairs with
      | some _, (_, fresh) :: _ => some fresh
      | some n, [] => some n.eraseMacroScopes
      | none, _ => none
    pure (.await bnd' ty?' e', pairs)
  | .if_ c t e =>
    let c' := renameSyntaxWith mapping c
    let t' ← alphaRenameItems mapping t
    let e' ← alphaRenameItems mapping e
    pure (.if_ c' t' e', [])
  | .match_ s arms =>
    let s' := renameSyntaxWith mapping s
    let arms' ← arms.mapM fun (nd, body) => do
      let oldPat := nd.getArg 1
      let (newPat, pairs) ← alphaMatchPattern mapping oldPat body
      let nd' := match nd with
        | .node info k args =>
          if args.size ≥ 2 then .node info k (args.set! 1 newPat) else nd
        | _ => nd
      let body' ← alphaRenameItems (pairs ++ mapping) body
      pure (nd', body')
    pure (.match_ s' arms', [])
  | .while_ c b =>
    let c' := renameSyntaxWith mapping c
    let b' ← alphaRenameItems mapping b
    pure (.while_ c' b', [])
  | .for_ x xs b =>
    let xs' := renameSyntaxWith mapping xs
    let pairs ← freshBinderPairs [x.getId]
    let x' := match pairs with
      | (_, fresh) :: _ => mkIdent fresh
      | [] => x
    let b' ← alphaRenameItems (pairs ++ mapping) b
    pure (.for_ x' xs' b', [])
  | .recurse => pure (.recurse, [])
  | .halt => pure (.halt, [])
  | .break_ => pure (.break_, [])
  | .continue_ => pure (.continue_, [])
  | .return_ e => pure (.return_ (renameSyntaxWith mapping e), [])
  | .throw_ e => pure (.throw_ (renameSyntaxWith mapping e), [])
  | .doTry b pat h =>
    let b' ← alphaRenameItems mapping b
    let pairs ← match errPatName? pat with
      | some n => freshBinderPairs [n]
      | none => pure []
    let pat' := renameSyntaxWith (pairs ++ mapping) pat
    let h' ← alphaRenameItems (pairs ++ mapping) h
    pure (.doTry b' pat' h', [])
  | .callback n ty b =>
    pure (.callback n (renameTermWith mapping ty) b, [])
  | .finally b => do
    let b' ← alphaRenameItems mapping b
    pure (.finally b', [])
  | .goto i args => pure (.goto i args, [])
  | .contStmt t => pure (.contStmt (renameTermWith mapping t), [])
end

/-- The *reference* name for state `i` (`name.St.s{i}`). -/
private meta def stIdent (name : Name) (i : Nat) : Ident :=
  mkIdent ((Name.mkStr (name ++ `St) s!"s{i}").eraseMacroScopes)

/-- The *declaration* name for state `i` (just `s{i}`). -/
private meta def stLocalName (i : Nat) : Ident :=
  mkIdent ((Name.mkSimple s!"s{i}").eraseMacroScopes)

/-- The *reference* name for specialized state helper `i` (`name.__stateStep_s{i}`). -/
private meta def stateStepIdent (name : Name) (i : Nat) : Ident :=
  mkIdent ((Name.mkStr name s!"__stateStep_s{i}").eraseMacroScopes)

/-- Whether a pure-bound variable is used as a `sendAllRaw`/`sendRaw` data argument in the items. -/
private meta partial def usesSendArg (ctx : Ctx) (f : Name) (items : List Item) : MacroM Bool :=
  items.anyM go
where
  go : Item → MacroM Bool := fun
  | .await _ _ e => do
    let eff ← classify ctx e
    pure (match eff with
     | .sendAll _ d | .send _ d => d.raw.isIdent && d.raw.getId == f
     | _ => false)
  | .if_ _ t e => do
    if (← usesSendArg ctx f t) then pure true else usesSendArg ctx f e
  | .match_ _ arms => arms.anyM (fun (_, b) => usesSendArg ctx f b)
  | .while_ _ b => usesSendArg ctx f b
  | .for_ _ _ b => usesSendArg ctx f b
  | .doTry b _ h => do
    if (← usesSendArg ctx f b) then pure true else usesSendArg ctx f h
  | _ => pure false

/-- Whether a pure-bound variable is used as an `if`-condition in the items. -/
private meta partial def usedAsCond (f : Name) (items : List Item) : Bool :=
  items.any go
where
  go : Item → Bool
  | .if_ c t e => (c.isIdent && c.getId == f) || usedAsCond f t || usedAsCond f e
  | .match_ _ arms => arms.any (fun (_, b) => usedAsCond f b)
  | .while_ _ b => usedAsCond f b
  | .for_ _ _ b => usedAsCond f b
  | .doTry b _ h => usedAsCond f b || usedAsCond f h
  | _ => false

/-- Whether a syntax subtree contains a reference to `f`. Application arguments are nested syntax nodes in
Lean's parser, so a direct-identifier check misses `handler head`'s `head` operand. -/
private meta partial def containsName (f : Name) (s : Syntax) : Bool :=
  match s with
  | .ident _ _ n _ => n.eraseMacroScopes == f.eraseMacroScopes || n.getRoot.eraseMacroScopes == f.eraseMacroScopes
  | .node _ _ args => args.any (containsName f)
  | _ => false

/-- Whether a pure-bound variable appears inside an **array-literal** `sendAllRaw`/`sendRaw` argument
(`#[x]` ⇒ the element, a `ByteArray`). -/
private meta partial def usesSendElem (ctx : Ctx) (f : Name) (items : List Item) : MacroM Bool :=
  items.anyM go
where
  go : Item → MacroM Bool := fun
  | .await _ _ e => do
    let eff ← classify ctx e
    pure (match eff with
     | .sendAll _ d | .send _ d =>
       (match d.raw[0]? with
        | some a => a.isAtom && a.getAtomVal == "#[" && containsName f d.raw
        | none => false)
     | _ => false)
  | .if_ _ t e => do
    if (← usesSendElem ctx f t) then pure true else usesSendElem ctx f e
  | .match_ _ arms => arms.anyM (fun (_, b) => usesSendElem ctx f b)
  | .while_ _ b => usesSendElem ctx f b
  | .for_ _ _ b => usesSendElem ctx f b
  | .doTry b _ h => do
    if (← usesSendElem ctx f b) then pure true else usesSendElem ctx f h
  | _ => pure false

/-- A field's type when it is used as the argument of a parameter function: the function's domain. For
example `handler head` ⇒ `Request.Head`, the handler's argument type — a field whose only use is passing it to
a typed function, with no `sendAll`/`if` use to read its type off. -/
private meta partial def findFnArg (ctx : Ctx) (f : Name) (items : List Item) : Option Term :=
  items.foldl (fun acc it => acc.orElse (fun _ => goItem it)) none
where
  sameName (a b : Name) : Bool := a.eraseMacroScopes == b.eraseMacroScopes
  goItem : Item → Option Term
  | .pureBind _ _ e => goTerm e
  | .pureStmt e => goTerm e
  | .await _ _ e => goTerm e
  | .if_ c t e => (goTerm c).orElse (fun _ => findFnArg ctx f t |>.orElse (fun _ => findFnArg ctx f e))
  | .match_ s arms =>
    (goTerm s).orElse (fun _ => arms.foldl (fun a (_, b) => a.orElse (fun _ => findFnArg ctx f b)) none)
  | .while_ c b => (goTerm c).orElse (fun _ => findFnArg ctx f b)
  | .for_ _ xs b => (goTerm xs).orElse (fun _ => findFnArg ctx f b)
  | .doTry b _ h => (findFnArg ctx f b).orElse (fun _ => findFnArg ctx f h)
  | _ => none
  goTerm (s : Syntax) : Option Term :=
    match s with
    | .node _ _ args =>
      let direct :=
        if args.size ≥ 2 && args[0]!.isIdent then
          match ctx.paramTys.find? (fun p => sameName p.1 args[0]!.getId) with
          | some (_, ty) =>
            match unparen ty.raw with
            | .node _ kk a =>
              if kk == `Lean.Parser.Term.arrow && a.size ≥ 1 &&
                 args[1:].toList.any (containsName f) then some ⟨a[0]!⟩ else none
            | _ => none
          | none => none
        else none
      direct.orElse (fun _ => args.foldl (fun a x => a.orElse (fun _ => goTerm x)) none)
    | _ => none

/-- The type of one state field, from its binding and (for pure-bound) how the continuation uses it. -/
private meta def fieldTypeFor (ctx : Ctx) (f : Name) (b : Bind) (rest : List Item) : MacroM Term := do
  match b with
  | .threaded ty => pure ty
  | .recvRes => `($(mkIdent `ByteArray))
  | .recvTimeoutRes => `(Option (Except IO.Error (Option ByteArray)))
  | .sendRes => `(Except IO.Error Unit)
  | .chanSendRes => `(LeanIn.Task.Sync.SendResult)
  | .chanRecvRes elem => `(LeanIn.Task.Sync.RecvResult $elem)
  | .unitRes => `(Unit)
  | .spawnCell elem => `(LeanIn.Runtime.RawCell $elem)
  | .spawnJoin elem => pure elem
  | .spawnAwaitRes r => pure r
  | .timerRetire => `(IO Unit)
  | .timeoutRes elem => `(Option $elem)
  | .typed ty => pure ty
  | .conn => Macro.throwError s!"async: the connection `{f}` cannot be a state field"
  | .pureB =>
    match ctx.failTo.bind (fun r => r.types.find? (fun (n, _) => n.eraseMacroScopes == f.eraseMacroScopes)) with
    | some (_, ty) => pure ty
    | none =>
      if (← usesSendArg ctx f rest) then `(Array ByteArray)
      else if (← usesSendElem ctx f rest) then `($(mkIdent `ByteArray))
      else if usedAsCond f rest then `($(mkIdent `Bool))
      else match findFnArg ctx f rest with
        | some ty => pure ty
        | none => Macro.throwError s!"async: cannot determine the type of state field `{f}` — bound \
          without an ascription and live across a suspension, and not used in a shape the compiler infers \
          (a `sendAllRaw`/`sendRaw` argument, an `if`-condition, or the argument of a parameter's arrow). \
          Ascribe it: `let {f} : T := …`"

/-- Whether a body item tree contains a `try` handler anywhere. -/
private meta partial def hasTryItems (items : List Item) : Bool :=
  items.any fun
    | .doTry .. => true
    | .if_ _ t e => hasTryItems t || hasTryItems e
    | .match_ _ arms => arms.any (fun (_, b) => hasTryItems b)
    | .while_ _ b => hasTryItems b
    | .for_ _ _ b => hasTryItems b
    | .callback _ _ b => hasTryItems b
    | .finally b => hasTryItems b
    | _ => false

/-- Whether an effect is a raw connection effect whose state transitions are eligible for private state-helper
emission: `recv`, `recvTimeout`, `stallRead`, `send`, `sendAll`, or `close`. -/
private meta def isRawConnEffect : Eff → Bool
  | .recv .. | .recvTimeout .. | .stallRead .. | .sendAll .. | .send .. | .close .. => true
  | _ => false

/-- Whether every `await` transitively in these items classifies to a raw connection effect. -/
private meta partial def rawEffectsOnly (ctx : Ctx) (items : List Item) : MacroM Bool := do
  match items with
  | [] => pure true
  | it :: rest => do
    let here ← match it with
      | .await _ _ e => pure (isRawConnEffect (← classify ctx e))
      | .if_ _ t e => do
        if ← rawEffectsOnly ctx t then rawEffectsOnly ctx e else pure false
      | .match_ _ arms => do
        let mut ok := true
        for (_, b) in arms do
          if ok then
            ok ← rawEffectsOnly ctx b
        pure ok
      | .while_ _ b => rawEffectsOnly ctx b
      | .for_ _ _ b => rawEffectsOnly ctx b
      | .doTry b _ h => do
        if ← rawEffectsOnly ctx b then rawEffectsOnly ctx h else pure false
      | .callback _ _ b => rawEffectsOnly ctx b
      | .finally b => rawEffectsOnly ctx b
      | _ => pure true
    if here then rawEffectsOnly ctx rest else pure false

/-- Whether a top-level `async def` machine is eligible for the private raw-effect state-helper emission:
non-direct, non-pinned, no callbacks, no finalizer, no `try` handler, and every transitive `await` a raw
connection effect. -/
private meta def rawSpecializable (ctx : Ctx) (hasCallbacks : Bool) (hasFinalizer : Bool)
    (items : List Item) : MacroM Bool := do
  if ctx.direct || ctx.pinnedBody || hasCallbacks || hasFinalizer then
    return false
  if hasTryItems items then
    return false
  if !hasAwait items then
    return false
  rawEffectsOnly ctx items

/-- A jump `name.step c (name.St.s{idx} args…)`, passing the state's live fields `args`. For an eligible
raw-effect machine with specialized helpers, the jump calls the target state's private helper directly with
the connection and field values, constructing no `St`. -/
private meta def jumpTerm (ctx : Ctx) (idx : Nat) (args : List Name) : MacroM Term := do
  let c := mkIdent ctx.conn
  let localId := mkIdent asyncLocalField
  let argTs := args.toArray.map (fun a => (mkIdent a : Term))
  if ctx.rawSpecialize then
    let helper := stateStepIdent ctx.name idx
    `($helper $c $localId $argTs*)
  else
    let step := mkIdent (ctx.name ++ `step)
    let cn := stIdent ctx.name idx
    if argTs.isEmpty then `($step $c $localId $cn) else `($step $c $localId ($cn $argTs*))

/-- The `recurse` jump: back to state 0 with the threaded parameters' current values. -/
private meta def recurseTerm (ctx : Ctx) : MacroM Term :=
  jumpTerm ctx 0 ctx.threaded

/-- A fresh name for a fail slot's error parameter, so it never captures a field the handler jump passes. -/
private meta def freshFailArg (route : CatchRoute) : Name :=
  let base := s!"__asyncFail{route.idx}"
  if route.fields.any (fun n => n.eraseMacroScopes == Name.mkSimple base) then
    Name.mkSimple (base ++ "_")
  else Name.mkSimple base

/-- Jump to the active catch handler, passing the caught error expression and the handler's live fields. -/
private meta def jumpToCatch (ctx : Ctx) (route : CatchRoute) (err : Term) : MacroM Term := do
  let c := mkIdent ctx.conn
  let localId := mkIdent asyncLocalField
  let args : List Term := err :: route.fields.map (fun n => (mkIdent n : Term))
  let argTs := args.toArray
  if ctx.rawSpecialize then
    let helper := stateStepIdent ctx.name route.idx
    `($helper $c $localId $argTs*)
  else
    let step := mkIdent (ctx.name ++ `step)
    let cn := stIdent ctx.name route.idx
    `($step $c $localId ($cn $argTs*))

/-- Insert the hidden local `__asyncLocal` immediately after a machine call's connection argument (the
first argument), so a generated runner receives `(c) (local : LeanIn.Task.Local) …`. -/
private meta def insertLocalAfterConn (args : List Term) : MacroM (List Term) := do
  let localTerm : Term := ⟨mkIdent asyncLocalField⟩
  match args with
  | c :: rest => pure (c :: localTerm :: rest)
  | [] => Macro.throwError "async: internal: machine call has no connection argument to thread the hidden local after"

/-- The binding a join's result variable gets: a `RawCell.await h` whose operand is the in-scope cell of a
typed spawn inherits `Except ε R` from that spawn; any other join keeps use-inference. -/
private meta def joinResultBind (scope : List (Name × Bind)) (h : Term) : Bind :=
  match unparen h.raw with
  | .ident _ _ n _ =>
    match scope.reverse.find? (fun (v, _) => v.eraseMacroScopes == n.eraseMacroScopes) with
    | some (_, .spawnCell res) => .spawnJoin res
    | _ => .pureB
  | _ => .pureB

/-- The binding an effect's result variable gets. -/
private meta def resultBind (scope : List (Name × Bind)) (eff : Eff) : Bind :=
  match eff with
  | .recv .. => .recvRes
  | .recvTimeout .. => .recvTimeoutRes
  | .stallRead .. => .recvTimeoutRes
  | .opRead .. => .recvTimeoutRes
  | .sendAll .. | .send .. | .opSendAll .. | .opSend .. => .sendRes
  | .chanSendOp .. => .chanSendRes
  | .chanRecvOp _ _ (some elem) => .chanRecvRes elem
  | .chanRecvOp _ _ none => .pureB
  | .mutexLockOp .. | .semaphoreAcquireOp .. => .unitRes
  | .spawn _ _ _ _ res => .spawnCell res
  | .spawnAwait _ _ _ res => .spawnAwaitRes res
  | .timerRaw .. => .timerRetire
  | .timeout _ _ _ (.join h) _ =>
    -- The race's element is the joined cell's element when the handle is an in-scope typed spawn cell;
    -- otherwise unknown, exactly as a bare join binds.
    match joinResultBind scope h with
    | .spawnJoin res => .timeoutRes res
    | _ => .pureB
  | .timeout _ _ _ _ (some elem) => .timeoutRes elem
  | .timeout .. => .pureB
  | .join h => joinResultBind scope h
  | .callback _ res _ => .typed res
  | .runMachine .. | .runMachineResult .. | .awaitOp .. | .pinnedRecvWithOp .. | .pinnedRecvAsyncOp ..
    | .selectOp .. => .pureB
  | _ => .pureB

/-- The fail slot for a raw `IO.Error` channel (`awaitOp`, channel ops, a `timeout` body), routed through
the enclosing `try`'s handler when inside one, else the machine's completion fail or the callback's direct
`__asyncFail` with the error mapped into `ε`. -/
private meta def ioFailTerm (ctx : Ctx) : MacroM Term := do
  match ctx.failTo with
  | some route => do
    let eId := mkIdent (freshFailArg route)
    let eTerm : Term := ⟨eId.raw⟩
    let mapped ← `(LeanIn.Runtime.IntoRaise.ofIOError $eTerm)
    let jump ← jumpToCatch ctx route mapped
    `(fun $eId => $jump)
  | none =>
    if ctx.direct then
      match ctx.fail with
      | some fail => `(fun e => $(mkIdent fail) (LeanIn.Runtime.IntoRaise.ofIOError e))
      | none => Macro.throwError "async: internal: direct callback machine has no fail continuation"
    else match ctx.done with
      | some c => `(fun e => ($(mkIdent c)).fail (LeanIn.Runtime.IntoRaise.ofIOError e))
      | none => `(fun e => throw e)

/-- The fail slot for a machine-call channel already in the enclosing raise type `ε` (`runMachineResult`,
`spawnAwait`, or a direct callback invocation): the catch handler jump inside a `try`, else the completion
fail or the callback's direct `__asyncFail`. -/
private meta def typedFailTerm (ctx : Ctx) : MacroM Term := do
  match ctx.failTo with
  | some route => do
    let eId := mkIdent (freshFailArg route)
    let eTerm : Term := ⟨eId.raw⟩
    let jump ← jumpToCatch ctx route eTerm
    `(fun $eId => $jump)
  | none =>
    if ctx.direct then
      match ctx.fail with
      | some fail => `(fun e => $(mkIdent fail) e)
      | none => Macro.throwError "async: internal: direct callback machine has no fail continuation"
    else match ctx.done with
      | some c => `(fun e => ($(mkIdent c)).fail e)
      | none => `(fun e => throw e)

/-- Build nested `let` bindings around `body`, in the given order, for operands bound once at the
start of an in-step ready lowering. -/
private meta def wrapTermLets (bindings : List (Ident × Term)) (body : Term) : MacroM Term := do
  let mut t := body
  for (id, val) in bindings.reverse do
    t ← `(let $id := $val; $t)
  pure t

/-- The wrapper fallback for an awaited channel, sync or select operation whose in-step ready attempt
found it not ready: the existing blocking wrapper on the already-bound push and wrapper op, through
`Machine.awaitOp (Machine.ContextRoute.mk __asyncLocal push)` or a pinned body's owner-lane route `awaitOp`. -/
private meta def awaitFallbackTerm (ctx : Ctx) (fail : Term) (k : Term) (pushId : Ident)
    (op : Term) : MacroM Term := do
  let localId := mkIdent asyncLocalField
  if ctx.pinnedBody then
    let abortId := mkIdent asyncAbortField
    let cId := mkIdent ctx.conn
    `((LeanIn.Runtime.PinnedConn.route $cId).awaitOp $localId $pushId $op $k $fail $abortId)
  else
    `(LeanIn.Async.Machine.awaitOp (LeanIn.Async.Machine.ContextRoute.mk $localId $pushId) $op $k $fail)

/-- The internal lowering exception for an awaited pinned receive in a compiled pinned body:
bind the push and receive operands once and emit the pure-headed eager-await helper call for the carried
connection, applying `run` to its plan. The helper attempts one owner-lane buffered settle and otherwise
runs the exact carried-route `awaitOp` path, so a declined take, present controls, an aliased or different
connection, a closed gate or a parked receive keeps the existing stop, fresh-token, closed-abort,
buffer-lifetime and no-loss semantics unchanged. -/
private meta def pinnedEagerAwaitTerm (ctx : Ctx) (eff : Eff) (k : Term) : CompileM Term := do
  let fail ← ioFailTerm ctx
  let cId := mkIdent ctx.conn
  let abortId := mkIdent asyncAbortField
  let localId := mkIdent asyncLocalField
  let pushId ← freshTermIdent ctx
  match eff with
  | .pinnedRecvWithOp push pc clock controls =>
    let pcId ← freshTermIdent ctx
    let clockId ← freshTermIdent ctx
    let controlsId ← freshTermIdent ctx
    let body ←
      `((LeanIn.Runtime.PinnedConn.awaitEagerRecvWith? $cId $pcId $clockId $controlsId $localId $pushId $k $fail $abortId).run)
    wrapTermLets [(pushId, push), (pcId, pc), (clockId, clock), (controlsId, controls)] body
  | .pinnedRecvAsyncOp push pc size =>
    let pcId ← freshTermIdent ctx
    let sizeId ← freshTermIdent ctx
    let body ←
      `((LeanIn.Runtime.PinnedConn.awaitEagerRecvAsync $cId $pcId $sizeId $localId $pushId $k $fail $abortId).run)
    wrapTermLets [(pushId, push), (pcId, pc), (sizeId, size)] body
  | _ => Macro.throwError "async: internal: not a pinned eager receive operation"

/-- The in-step ready lowering for an awaited channel send/receive, mutex lock or semaphore acquire:
bind the push and operand terms once, run the public synchronous `try…` action on those bindings,
continue directly with the typed ready outcome, and on the not-ready outcome (`full`/`empty`/`false`)
fall back to the existing wrapper through the neutral or pinned-body `awaitOp`. No suspension token,
context or stop registration is created on the ready branch; a pinned ready branch continues inline on
the current step's owner lane. -/
private meta def readyOpTerm (ctx : Ctx) (eff : Eff) (k : Term) : CompileM Term := do
  let fail ← ioFailTerm ctx
  match eff with
  | .chanSendOp push ch v =>
    let pId ← freshTermIdent ctx
    let chId ← freshTermIdent ctx
    let vId ← freshTermIdent ctx
    let rId ← freshTermIdent ctx
    let op ← `(LeanIn.Task.Sync.Channel.send $chId $vId)
    let fb ← awaitFallbackTerm ctx fail k pId op
    let body ← `(
      LeanIn.Task.Sync.Channel.trySend $chId $vId $pId >>= fun ($rId : LeanIn.Task.Sync.SendResult) =>
        match $rId:term with
        | .sent => $k $rId
        | .closed => $k $rId
        | .full => $fb)
    wrapTermLets [(pId, push), (chId, ch), (vId, v)] body
  | .chanRecvOp push ch _ =>
    let pId ← freshTermIdent ctx
    let chId ← freshTermIdent ctx
    let rId ← freshTermIdent ctx
    let op ← `(LeanIn.Task.Sync.Channel.recv $chId)
    let fb ← awaitFallbackTerm ctx fail k pId op
    let body ← `(
      LeanIn.Task.Sync.Channel.tryRecv $chId $pId >>= fun $rId =>
        match $rId:term with
        | .value _ => $k $rId
        | .closed => $k $rId
        | .empty => $fb)
    wrapTermLets [(pId, push), (chId, ch)] body
  | .mutexLockOp push m =>
    let pId ← freshTermIdent ctx
    let mId ← freshTermIdent ctx
    let bId ← freshTermIdent ctx
    let op ← `(LeanIn.Task.Sync.Mutex.lock $mId)
    let fb ← awaitFallbackTerm ctx fail k pId op
    let body ← `(
      LeanIn.Task.Sync.Mutex.tryLock $mId >>= fun $bId =>
        if $bId then $k () else $fb)
    wrapTermLets [(pId, push), (mId, m)] body
  | .semaphoreAcquireOp push s =>
    let pId ← freshTermIdent ctx
    let sId ← freshTermIdent ctx
    let bId ← freshTermIdent ctx
    let op ← `(LeanIn.Task.Sync.Semaphore.acquire $sId)
    let fb ← awaitFallbackTerm ctx fail k pId op
    let body ← `(
      LeanIn.Task.Sync.Semaphore.tryAcquire $sId >>= fun $bId =>
        if $bId then $k () else $fb)
    wrapTermLets [(pId, push), (sId, s)] body
  | _ => Macro.throwError "async: internal: not a ready channel or sync operation"

/-- The in-step ready lowering for an awaited `Runtime.select arm arms`: bind push, arm and arms
once, scan `arm :: arms` in list order with the public `Task.Join.value?` over the `.cell` arms —
`.timer`, `.submitted` and `.deadline` arms are skipped by the synchronous scan because a timer or
deadline becomes ready only through an executor-delivered fire and the scan does not probe retained
submissions or deadlines, so an already-resolved later cell still wins — and continue directly with
the first ready cell's mapped value. When no cell is ready, fall back to the existing `Runtime.select`
wrapper on the same bound locals through the neutral or pinned-body `awaitOp`. No select registration,
withdrawal or claim runs in the ready scan; the fallback preserves first-completion claim, loser
withdrawal, retention, cancellation, timer/deadline retirement and owner-lane commit. -/
private meta def readySelectTerm (ctx : Ctx) (fail : Term) (k : Term)
    (push arm arms : Term) : CompileM Term := do
  let pId ← freshTermIdent ctx
  let armId ← freshTermIdent ctx
  let armsId ← freshTermIdent ctx
  let foundId ← freshTermIdent ctx
  let vId ← freshTermIdent ctx
  let fb ← awaitFallbackTerm ctx fail k pId (← `(LeanIn.Runtime.select $armId $armsId))
  let body ← `(
    (($armId :: $armsId).foldlM
      (fun acc a =>
        match acc with
        | some v => pure (some v)
        | none =>
          match a with
          | .cell cell onValue =>
            LeanIn.Task.Join.value? cell >>= fun v? =>
              match v? with
              | some v => pure (some (onValue v))
              | none => pure none
          | .timer _ _ _ => pure none
          | .submitted _ _ | .deadline _ _ _ => pure none)
      none) >>= fun $foundId =>
      (match $foundId:term with
       | some $vId => $k $vId
       | none => $fb))
  wrapTermLets [(pId, push), (armId, arm), (armsId, arms)] body

/-- The `start` form a Tier-1 `timeout` body lowers to: the body's plain completion form with the race's
completion in the callee's done/continuation slot — `deadlineCell` itself wraps both arms' resolutions as
executor steps, so the forms stay plain. The race's completion is ascribed to the body's element type `α`
where the classifier knows it, so the completion record's `.ok`/`.error` resolve without relying on
postponed elaboration. `sleepRaw`'s resume is a bare `IO Unit` action (`Runtime/Io.lean`), not a value
continuation, so the sleep body's start feeds it `k ()` — the race's element stays `Unit`. -/
private meta def timeoutStartTerm (ctx : Ctx) (body : Eff) : CompileM Term := do
  match body with
  | .runMachine fn args =>
    let argTs := args.toArray
    `(fun k => $fn $argTs* k)
  | .runMachineResult callee withAbort args =>
    let args' ← insertLocalAfterConn args
    let argTs := args'.toArray
    let r ← `(%machineRunResult $(mkIdent callee))
    let elem ← `(Except $(ctx.raiseTy) $r)
    let abortId := mkIdent asyncAbortField
    `(fun (k : $elem → IO Unit) => $(mkIdent withAbort) $argTs*
      ({ done := fun v => k (.ok v), fail := fun e => k (.error e) } :
        LeanIn.Async.CompletionOf $(ctx.raiseTy) $r)
      $abortId)
  | .spawnAwait push withAbort args res => do
    let args' ← insertLocalAfterConn args
    let argTs := args'.toArray
    let elem ← `(Except $(ctx.raiseTy) $res)
    let abortId := mkIdent asyncAbortField
    if ctx.pinnedBody then
      let cId := mkIdent ctx.conn
      `(fun (k : $elem → IO Unit) =>
        (LeanIn.Runtime.PinnedConn.route $cId).commitStart2 $abortId
          (fun __asyncDoneK __asyncFailK =>
            $(mkIdent withAbort) $push $argTs*
              ({ done := __asyncDoneK, fail := __asyncFailK } :
                LeanIn.Async.CompletionOf $(ctx.raiseTy) $res)
              $abortId)
          (fun v => k (.ok v)) (fun e => k (.error e)))
    else
      `(fun (k : $elem → IO Unit) => $(mkIdent withAbort) $push $argTs*
      ({ done := fun v => k (.ok v), fail := fun e => k (.error e) } :
        LeanIn.Async.CompletionOf $(ctx.raiseTy) $res)
      $abortId)
  | .awaitOp push op =>
    let fail ← ioFailTerm ctx
    let localId := mkIdent asyncLocalField
    if ctx.pinnedBody then
      let abortId := mkIdent asyncAbortField
      let cId := mkIdent ctx.conn
      `(fun k => (LeanIn.Runtime.PinnedConn.route $cId).awaitOp $localId $push $op k $fail $abortId)
    else
      `(fun k => LeanIn.Async.Machine.awaitOp (LeanIn.Async.Machine.ContextRoute.mk $localId $push) $op k $fail)
  | .pinnedRecvWithOp .. | .pinnedRecvAsyncOp .. =>
    -- The internal lowering exception inside a timeout body: keep the continuation binder fresh and the
    -- operand bindings inside the lambda, applying `run` to the pure plan; the helper falls back to the
    -- exact carried-route `awaitOp` path, keeping stop, fresh-token and closed-abort semantics unchanged.
    let kId ← freshTermIdent ctx
    let inner ← pinnedEagerAwaitTerm ctx body ⟨kId.raw⟩
    `(fun $kId => $inner)
  | .chanRecvOp .. | .chanSendOp .. | .mutexLockOp .. | .semaphoreAcquireOp .. =>
    let kId ← freshTermIdent ctx
    let inner ← readyOpTerm ctx body ⟨kId.raw⟩
    `(fun $kId => $inner)
  | .selectOp push arm arms =>
    let fail ← ioFailTerm ctx
    let kId ← freshTermIdent ctx
    let inner ← readySelectTerm ctx fail ⟨kId.raw⟩ push arm arms
    `(fun $kId => $inner)
  | .sleep sched d =>
    `(fun (k : Unit → IO Unit) => LeanIn.Runtime.Io.sleepRaw $sched $d (k ()))
  | .join h =>
    if ctx.pinnedBody then
      let abortId := mkIdent asyncAbortField
      let cId := mkIdent ctx.conn
      `(fun k =>
        (LeanIn.Runtime.PinnedConn.route $cId).commitStart $abortId
          (LeanIn.Runtime.RawCell.await $h) k)
    else
      `(fun k => LeanIn.Runtime.RawCell.await $h k)
  | _ => Macro.throwError "async: internal: the `timeout` body is not Tier-1"

/-- The suspension for one effect, with continuation `cont`. A source ascription (`let x : T := await …`)
applies to the binder itself, so a mismatched ascription fails at elaboration whether the value is live into a
later state or not — the alternative is that a dead binding's ascription silently disappears. -/
private meta def suspendTerm (ctx : Ctx) (eff : Eff) (bnd : Option Name) (ty? : Option Term)
    (cont : Term) : CompileM Term := do
  -- A binder carrying the source ascription when there is one.
  let annot (bv : Name) : MacroM Term :=
    match ty? with
    | some t => `(fun ($(mkIdent bv) : $t) => $cont)
    | none => `(fun $(mkIdent bv) => $cont)
  match eff with
  | .recv conn size =>
    let bv := bnd.getD `bs
    -- Cleanup ownership is single on every failure path. A *completion* failure is closed by the loop
    -- (`readDone` and `opDone` close after the raw callback and raise if the shim refuses), and a *submission
    -- refusal* is closed by the primitive itself before it resumes — so the generated error arms do nothing;
    -- closing here too would submit a second close for one failure. The end-of-stream arm is the machine's
    -- own: nobody else closes a connection whose peer simply left, so it closes, and a refusal is raised
    -- (`closeAfterFailure`) because a refused cleanup leaves the connection open with a step that has ended.
    -- A pattern cannot carry the ascription, so it is checked in the branch body.
    let checked : MacroM Term :=
      match ty? with
      | some t => `(let _ : $t := $(mkIdent bv); $cont)
      | none => pure cont
    let body ← checked
    let read ← match size with
      | some z => `(LeanIn.Runtime.Io.recvRaw $conn $z)
      | none => `(LeanIn.Runtime.Io.recvRaw $conn)
    `($read (fun
        | .ok (some $(mkIdent bv)) => $body
        | .ok none => LeanIn.Runtime.Io.closeAfterFailure $conn
        | .error _ => pure ()))
  | .stallRead conn d z =>
    let bv := bnd.getD `r
    let k ← annot bv
    `(LeanIn.Runtime.Io.recvStallRaw $conn $d $z $k)
  | .recvTimeout conn sched d z =>
    let bv := bnd.getD `r
    let k ← annot bv
    `(LeanIn.Runtime.Io.recvTimeoutRaw $conn $sched $d $z $k)
  | .sleep sched d =>
    -- The resume takes no argument; a bound sleep result is `()`, bound in the continuation so a
    -- `let u := await (sleepRaw …)` has its name in scope (`u : Unit`; an ascription to another type is a
    -- loud elaboration mismatch on the binding itself).
    match bnd with
    | none => `(LeanIn.Runtime.Io.sleepRaw $sched $d ($cont))
    | some bv =>
      match ty? with
      | some t => `(LeanIn.Runtime.Io.sleepRaw $sched $d (let $(mkIdent bv) : $t := (); $cont))
      | none => `(LeanIn.Runtime.Io.sleepRaw $sched $d (let $(mkIdent bv) := (); $cont))
  | .runVM m =>
    let bv := bnd.getD `v
    let k ← annot bv
    `(LeanIn.Runtime.VM.runAsync $m $k)
  | .pinnedRecvWithOp .. | .pinnedRecvAsyncOp .. =>
    -- The internal lowering exception for an awaited pinned receive in a pinned body: bind push and
    -- receive operands once and run the pure-headed eager helper on the carried connection; a declined
    -- take, present controls, aliased connection or closed gate falls back inside the helper to the exact
    -- existing route `awaitOp` path, preserving stop, fresh-token, closed-abort and no-loss semantics.
    let bv := bnd.getD `v
    let k ← annot bv
    pinnedEagerAwaitTerm ctx eff k
  | .awaitOp push op =>
    -- No cell and no carrier hop of the generator's own: the backend's `Awaitable` instance starts the
    -- computation as one step and resumes this machine's continuation with its result, or the machine's
    -- failure channel for a step that throws. The LeanIn instance catches a raw `IO.Error` thrown by the
    -- computation's synchronous step, by an item under the await context token, or by an item pushed through
    -- the awaited context routes and delivers `fail` once. A pinned-body machine uses the pinned route helper
    -- instead, which builds the operation context from its bound owner-lane context and commits the
    -- continuation onto the connection owner lane; that helper keeps raw-throw propagation (the pinned-route
    -- limit).
    let bv := bnd.getD `v
    let k ← annot bv
    let fail ← ioFailTerm ctx
    let localId := mkIdent asyncLocalField
    if ctx.pinnedBody then
      let abortId := mkIdent asyncAbortField
      let cId := mkIdent ctx.conn
      `((LeanIn.Runtime.PinnedConn.route $cId).awaitOp $localId $push $op $k $fail $abortId)
    else
      `(LeanIn.Async.Machine.awaitOp (LeanIn.Async.Machine.ContextRoute.mk $localId $push) $op $k $fail)
  | .chanRecvOp .. | .chanSendOp .. | .mutexLockOp .. | .semaphoreAcquireOp .. =>
    -- Attempt the public synchronous ready operation in-step on operands bound once; ready outcomes
    -- continue directly with the typed result, and a not-ready outcome falls back to the existing
    -- blocking wrapper (pinned bodies keep their route `awaitOp`).
    let bv := bnd.getD `v
    let k ← annot bv
    readyOpTerm ctx eff k
  | .selectOp push arm arms =>
    -- Scan the select's cell arms in list order in-step on operands bound once; the first ready cell
    -- continues directly with its mapped value, and no ready cell falls back to the existing
    -- `Runtime.select` wrapper (pinned bodies keep their route `awaitOp`), which preserves
    -- first-completion claim, withdrawal, retention, cancellation, timer/deadline retirement and
    -- owner-lane commit while the ready scan skips `.timer`/`.submitted`/`.deadline` arms.
    let bv := bnd.getD `v
    let k ← annot bv
    let fail ← ioFailTerm ctx
    readySelectTerm ctx fail k push arm arms
  | .runMachine fn args =>
    -- Callback-style path left unchanged: a tagged generated `run` ends in `CompletionOf` (classified
    -- as `runMachineResult`), so a callback-shaped `run` keeps its plain continuation argument.
    let bv := bnd.getD `v
    let argTs := args.toArray
    let k ← annot bv
    `($fn $argTs* $k)
  | .runMachineResult _ withAbort args =>
    let bv := bnd.getD `v
    let args' ← insertLocalAfterConn args
    let argTs := args'.toArray
    let k ← annot bv
    let fail ← typedFailTerm ctx
    let abortId := mkIdent asyncAbortField
    `($(mkIdent withAbort) $argTs*
      ({ done := $k, fail := $fail } : LeanIn.Async.CompletionOf $(ctx.raiseTy) _)
      $abortId)
  | .spawnAwait push withAbort args _ =>
    -- A spawn-awaited machine: the caller's own continuation is the completion the generator fills, so
    -- the child's terminal step calls it inline on its completing thread — the parent suspends here and
    -- nothing returns a handle. The fail slot is the caller's fail routing, one raise type per family.
    -- The child starts through the generated with-abort runner with the caller's destination appended.
    -- A pinned-body machine wraps the child completion so both its done and typed-fail continuations commit
    -- onto the connection owner lane, while the child's inherited abort destination stays unchanged.
    let bv := bnd.getD `v
    let args' ← insertLocalAfterConn args
    let argTs := args'.toArray
    let k ← annot bv
    let fail ← typedFailTerm ctx
    let abortId := mkIdent asyncAbortField
    if ctx.pinnedBody then
      let cId := mkIdent ctx.conn
      `((LeanIn.Runtime.PinnedConn.route $cId).commitStart2 $abortId
        (fun __asyncDoneK __asyncFailK =>
          $(mkIdent withAbort) $push $argTs*
            ({ done := __asyncDoneK, fail := __asyncFailK } :
              LeanIn.Async.CompletionOf $(ctx.raiseTy) _)
            $abortId)
        $k $fail)
    else
      `($(mkIdent withAbort) $push $argTs*
        ({ done := $k, fail := $fail } : LeanIn.Async.CompletionOf $(ctx.raiseTy) _)
        $abortId)
  | .callback cb _ captures =>
    -- A declared callback invoked machine-to-machine: the callback's direct-continuation entry receives
    -- the caller's continuation, its fail channel, and the current values of the captured parameters —
    -- no `CompletionOf` record, cell, spawn, or `Task.EAsync` wrapper at the call site.
    let bv := bnd.getD `v
    let k ← annot bv
    let fail ← typedFailTerm ctx
    let cId := mkIdent ctx.conn
    let capArgs := captures.toArray.map (fun (p, _) => (captureArgIdent ctx p : Term))
    let target := mkIdent ((ctx.parent ++ cb ++ `run).eraseMacroScopes)
    let abortId := mkIdent asyncAbortField
    let localId := mkIdent asyncLocalField
    `($target $cId $localId $capArgs* $k $fail $abortId)
  | .spawn push withAbort _ args _ =>
    -- A spawned machine: the spawner allocates the completion cell, pushes the machine's first step onto
    -- the executor through the app's own inject, and hands the cell back as the handle. Nothing suspends
    -- here — the handle is a value, and the join is the suspension. The child starts through the generated
    -- with-abort runner with the caller's destination appended; the cell is not resolved on an abort.
    let args' ← insertLocalAfterConn args
    let argTs := args'.toArray
    let abortId := mkIdent asyncAbortField
    match bnd with
    | some bv =>
      let k ← annot bv
      `($(mkIdent withAbort) $push $argTs* $abortId >>= $k)
    | none =>
      `($(mkIdent withAbort) $push $argTs* $abortId >>= fun _ => $cont)
  | .join h =>
    -- A pinned-body machine commits the join's continuation onto the connection owner lane; the raw cell
    -- await is the start form, so an already-ready cell queues its continuation there too and a refused
    -- commit runs no caller code.
    let bv := bnd.getD `v
    let k ← annot bv
    if ctx.pinnedBody then
      let abortId := mkIdent asyncAbortField
      let cId := mkIdent ctx.conn
      `((LeanIn.Runtime.PinnedConn.route $cId).commitStart $abortId
        (LeanIn.Runtime.RawCell.await $h) $k)
    else
      `(LeanIn.Runtime.RawCell.await $h $k)
  | .newCell =>
    match bnd with
    | some bv =>
      let k ← annot bv
      `(LeanIn.Runtime.RawCell.new >>= $k)
    | none => `(LeanIn.Runtime.RawCell.new >>= fun _ => $cont)
  | .resolve cell v =>
    -- A bound resolution binds the `Unit` in the continuation, so a `let r := await (resolve …)` keeps its
    -- name (and its ascription) rather than silently dropping both.
    match bnd with
    | some bv => `(LeanIn.Runtime.RawCell.resolve $cell $v >>= $(← annot bv))
    | none => `(LeanIn.Runtime.RawCell.resolve $cell $v >>= fun _ => $cont)
  | .select h0 h1 =>
    let bv := bnd.getD `v
    let k ← annot bv
    `(LeanIn.Runtime.selectRaw $h0 $h1 $k)
  | .accept l push =>
    let bv := bnd.getD `c
    let k ← annot bv
    `(LeanIn.Runtime.Io.acceptRaw $l $push $k)
  -- A write's failure policy is the same whether its result is bound or discarded: the operation returns its
  -- `Except`, and an unbound result simply discards it. Binding the result is the only way to inspect the
  -- failure; it does not change whether the continuation runs. The receiver is the one the author named.
  | .sendAll conn d =>
    match bnd with
    | some bv =>
      let k ← annot bv
      `(LeanIn.Runtime.Io.sendAllRaw $conn $d $k)
    | none =>
      `(LeanIn.Runtime.Io.sendAllRaw $conn $d (fun _ => $cont))
  | .send conn d =>
    match bnd with
    | some bv =>
      let k ← annot bv
      `(LeanIn.Runtime.Io.sendRaw $conn $d $k)
    | none =>
      `(LeanIn.Runtime.Io.sendRaw $conn $d (fun _ => $cont))
  -- The neutral operations submit through the interface, which the machine receives as a parameter. A
  -- transport failure is the native abort source: it calls the state's internal `__asyncAbort` directly,
  -- bypassing every typed catch handler and `CompletionOf.fail`; a successful or stalled result continues
  -- through the generator's value continuation with the source's result value preserved.
  | .opRead ops d n =>
    let bv := bnd.getD `v
    let k ← annot bv
    let abortId := mkIdent asyncAbortField
    `(LeanIn.Async.Op.read $ops $d $n (fun (r : LeanIn.Async.Op.ReadResult) => match r with
        | none => $k none
        | some (.ok data) => $k (some (.ok data))
        | some (.error e) => $abortId e))
  | .opSend ops data =>
    let abortId := mkIdent asyncAbortField
    match bnd with
    | some bv =>
      let k ← annot bv
      `(LeanIn.Async.Op.send $ops $data (fun (r : Except IO.Error Unit) => match r with
          | .ok () => $k (.ok ())
          | .error e => $abortId e))
    | none =>
      `(LeanIn.Async.Op.send $ops $data (fun (r : Except IO.Error Unit) => match r with
          | .ok () => $cont
          | .error e => $abortId e))
  | .opSendAll ops data =>
    let abortId := mkIdent asyncAbortField
    match bnd with
    | some bv =>
      let k ← annot bv
      `(LeanIn.Async.Op.sendAll $ops $data (fun (r : Except IO.Error Unit) => match r with
          | .ok () => $k (.ok ())
          | .error e => $abortId e))
    | none =>
      `(LeanIn.Async.Op.sendAll $ops $data (fun (r : Except IO.Error Unit) => match r with
          | .ok () => $cont
          | .error e => $abortId e))
  | .timerRaw push clock d cancel cell v =>
    -- A first-class timer arm: it arms the timer and binds the retirement action — an in-step effect
    -- like `newCell`/`resolve`, no suspension. The retired entry leaves the cell unresolved; the caller
    -- owns the cell's fate.
    match bnd with
    | some bv =>
      let k ← annot bv
      `(LeanIn.Runtime.timerRaw $push $clock $d $cancel $cell $v >>= $k)
    | none =>
      `(LeanIn.Runtime.timerRaw $push $clock $d $cancel $cell $v >>= fun _ => $cont)
  | .timeout push clock d body _ =>
    -- The deadline race: arm the deadline, start the body with the completion `deadlineCell` hands it
    -- (both arms' resolutions are delivered executor-side by `deadlineCell` itself), then park on the
    -- race's first-wins cell. The bound value is the race result `Option α`.
    let bv := bnd.getD `v
    let k ← annot bv
    let start ← timeoutStartTerm ctx body
    `(LeanIn.Runtime.deadlineCell $push $clock $d $start >>= fun __asyncTimeoutCell =>
      LeanIn.Runtime.RawCell.await __asyncTimeoutCell $k)
  | _ => Macro.throwError "async: unsupported effect"

/-- Whether a path's last item is a terminal — `recurse`, `break`, `continue`, `halt`, or a close — so
appending a continuation after it (the code following an `if`/loop body) would be unreachable and must be
skipped. -/
private meta partial def endsTerminal (ctx : Ctx) (items : List Item) : MacroM Bool :=
  match items.getLast? with
  | some .recurse => pure true
  | some .break_ => pure true
  | some .continue_ => pure true
  | some .halt => pure true
  | some (.return_ _) => pure true
  | some (.throw_ _) => pure true
  | some (.await _ _ e) => do
    let eff ← classify ctx e
    pure (match eff with | .close _ => true | .opClose _ => true | _ => false)
  -- A close may be followed by a pure tail, so the check looks past pure items for the terminal.
  | some (.pureStmt _) | some (.pureBind ..) => endsTerminal ctx items.dropLast
  | _ => pure false

/-- Rewrite `continue` items at a `for` body's own level to take the loop's increment first — a skipped
iteration owes the counter too, or the loop never advances. A `continue` inside a nested loop belongs to that
loop and is left alone (the recursion enters `if`/`match` but never `while`/`for`). -/
private meta partial def incContinues (i : Ident) (inc : Term) : List Item → List Item
  | [] => []
  | .continue_ :: rest => .pureBind i none inc :: .continue_ :: incContinues i inc rest
  | .if_ c t e :: rest => .if_ c (incContinues i inc t) (incContinues i inc e) :: incContinues i inc rest
  | .match_ s arms :: rest => .match_ s (arms.map (fun (nd, b) => (nd, incContinues i inc b))) :: incContinues i inc rest
  | .doTry b p h :: rest => .doTry (incContinues i inc b) p (incContinues i inc h) :: incContinues i inc rest
  | item :: rest => item :: incContinues i inc rest


/-- The `return e` of an inlined callback: check `e` against the callback's result type, bind the
call-site awaited binder (with its source ascription when present), and run the call-site continuation.
An unbound result is still evaluated and type-checked. -/
private meta def inlineReturnTerm (ir : InlineRet) (e : Syntax) : MacroM Term := do
  let eTerm : Term := ⟨e⟩
  let resTy := ir.resTy
  match ir.binder?, ir.ty? with
  | some bv, some t =>
    let bvId := mkIdent bv
    `(let $bvId : $t := ($eTerm : $resTy); $(ir.cont))
  | some bv, none =>
    let bvId := mkIdent bv
    `(let $bvId := ($eTerm : $resTy); $(ir.cont))
  | none, _ =>
    `(let _ := ($eTerm : $resTy); $(ir.cont))
/-- The tail a close may be followed by: every statement runs after the socket goes, so nothing that
suspends is allowed. Pure statements and a completion (`return`/`throw`, or an `if` of them) are the uses. -/
private meta def closeTail (ctx : Ctx) : List Item → MacroM Term
  | [] => `(pure ())
  | [.return_ e] => do
    match ctx.inlineRet with
    | some ir => inlineReturnTerm ir e
    | none =>
      let some done := ctx.done
        | Macro.throwError "async: `return` after `closeRaw` needs a result-bearing declaration"
      if ctx.direct then `($(mkIdent done) $(⟨e⟩))
      else `(($(mkIdent done)).done $(⟨e⟩) >>= fun _ => pure ())
  | [.throw_ e] => do
    if ctx.direct then
      match ctx.fail with
      | some fail => `($(mkIdent fail) $(⟨e⟩))
      | none => Macro.throwError "async: internal: direct callback machine has no fail continuation"
    else match ctx.done with
      | some done => `(($(mkIdent done)).fail $(⟨e⟩) >>= fun _ => pure ())
      | none => `(throw $(⟨e⟩))
  | [.if_ c t e] => do
    let tt ← closeTail ctx t
    let ee ← closeTail ctx e
    `(if $(⟨c⟩) then $tt else $ee)
  | [.pureStmt s] => `($(⟨s⟩) >>= fun _ => pure ())
  | .pureStmt s :: rs => do
    let t ← closeTail ctx rs
    `($(⟨s⟩) >>= fun _ => $t)
  | .pureBind pat none s :: rs => do
    let t ← closeTail ctx rs
    `(let $(⟨pat⟩) := $(⟨s⟩); $t)
  | .pureBind pat (some ty) s :: rs => do
    let t ← closeTail ctx rs
    `(let $(⟨pat⟩) : $ty := $(⟨s⟩); $t)
  | _ => Macro.throwError "async: only pure statements or a completion may follow `closeRaw`"

/-- The type term a binding exposes for dependency analysis, when it carries one. -/
private meta def bindTypeTerm? : Bind → Option Term
  | .threaded ty => some ty
  | .typed ty => some ty
  | .chanRecvRes elem => some elem
  | .spawnCell elem => some elem
  | .spawnJoin elem => some elem
  | .spawnAwaitRes r => some r
  | .timeoutRes elem => some elem
  | _ => none

mutual
/-- Whether a do-item mentions the local `f` anywhere, including patterns and type ascriptions. -/
private meta partial def itemMentionsName (f : Name) : Item → Bool
  | .pureBind pat ty? e =>
    containsName f pat || ty?.any (fun t => containsName f t.raw) || containsName f e
  | .pureStmt e => containsName f e
  | .await b ty? e =>
    b.any (fun n => n.eraseMacroScopes == f.eraseMacroScopes) ||
      ty?.any (fun t => containsName f t.raw) || containsName f e
  | .if_ c t e => containsName f c || itemsMentionName f t || itemsMentionName f e
  | .match_ s arms =>
    containsName f s || arms.any (fun (nd, b) => containsName f nd || itemsMentionName f b)
  | .while_ c b => containsName f c || itemsMentionName f b
  | .for_ x xs b =>
    x.getId.eraseMacroScopes == f.eraseMacroScopes || containsName f xs || itemsMentionName f b
  | .doTry b pat h =>
    itemsMentionName f b || containsName f pat || itemsMentionName f h
  | .return_ e => containsName f e
  | .throw_ e => containsName f e
  | .callback _ ty b => containsName f ty.raw || itemsMentionName f b
  | .finally b => itemsMentionName f b
  | .goto _ args =>
    args.any (fun n => n.eraseMacroScopes == f.eraseMacroScopes ||
      n.getRoot.eraseMacroScopes == f.eraseMacroScopes)
  | .contStmt t => containsName f t.raw
  | _ => false

/-- Whether a list of do-items mentions the local `f` anywhere. -/
private meta partial def itemsMentionName (f : Name) (items : List Item) : Bool :=
  items.any (itemMentionsName f)
end

/-- The join item of an immediate single-use bound spawn+join: the item list after the spawn must start
with an awaited `RawCell.await` whose handle is the spawn's cell binder, and no occurrence of that cell
handle (reference, ascription or nested binder) may appear in the join ascription or after the join. -/
private meta def immediateSpawnJoin? (ctx : Ctx) (cellBnd : Option Name) (rest : List Item) :
    MacroM (Option (Option Name × Option Term × List Item)) := do
  match cellBnd with
  | none => pure none
  | some cell =>
    if cell.isAnonymous || cell == `_ then return none
    match rest with
    | .await joinBnd joinTy? joinE :: rest2 => do
      match ← classify ctx joinE with
      | .join h =>
        match unparen h.raw with
        | .ident _ _ n _ =>
          if n.eraseMacroScopes != cell.eraseMacroScopes then return none
          if joinTy?.any (fun t => containsName cell t.raw) then return none
          if itemsMentionName cell rest2 then return none
          pure (some (joinBnd, joinTy?, rest2))
        | _ => pure none
      | _ => pure none
    | _ => pure none

mutual
/-- Compile an inlined completion callback at its single invocation site into the caller's state list,
mapping `return e` to the call-site awaited binder and continuation and `throw e` to the caller's fail
route. The callback body is alpha-renamed and its captured authored parameters resolve through the caller's
fresh parameter aliases. -/
private meta partial def compileInlineCallback (ctx : Ctx) (cb : Name) (resTy : Term)
    (bnd : Option Name) (ty? : Option Term) (cont : Term) (callerRest : List Item)
    (scope : List (Name × Bind)) : CompileM Term := do
  let body ← match ctx.callbackBodies.find? (fun (n, _) => n == cb) with
    | some (_, b) => pure b
    | none => Macro.throwError s!"async: internal: missing body for inlined callback `{cb}`"
  let activeAliases := ctx.paramAliases.filter fun (p, _) =>
    ctx.paramFields.any (fun (q, _) => q.eraseMacroScopes == p.eraseMacroScopes)
  let bodyItems ← alphaRenameItems activeAliases body
  let resTy' := renameTermWith activeAliases resTy
  let contNames := (usedNames ctx.callbacks cont.raw).map (·.eraseMacroScopes)
  let live := addUniqueNames ctx.inlineLive contNames
  -- When the caller has a terminal fail channel (no active `try` handler), the inlined body keeps the
  -- callback family's `__asyncFail` continuation name bound to the caller's fail routing: this preserves
  -- the callback fail-channel diagnostic and routes every terminal fail to the caller's typed fail.
  let needFailAlias := !ctx.direct && ctx.failTo.isNone
  let failTy ← `($(ctx.raiseTy) → IO Unit)
  let failScope : List (Name × Bind) :=
    if needFailAlias then [(`__asyncFail, .typed failTy)] else []
  let live := if needFailAlias then addUniqueNames live [`__asyncFail] else live
  let aliasScope := aliasScopeEntries ctx.paramAliases ctx.paramFields
  let rawScope := scope ++ aliasScope ++ failScope
  -- A caller variable read only by the continuation still needs a state field type inside the inlined
  -- body's suspensions; infer it exactly as the caller's own continuation would.
  let mut cbScope : List (Name × Bind) := []
  for (n, b) in rawScope do
    let n' := n.eraseMacroScopes
    let isPure := match b with | .pureB => true | _ => false
    if live.contains n' && isPure &&
        !aliasScope.any (fun (a, _) => a.eraseMacroScopes == n') &&
        !ctx.paramFields.any (fun (p, _) => p.eraseMacroScopes == n') then
      let ty ← fieldTypeFor ctx n b callerRest
      cbScope := cbScope ++ [(n, .typed ty)]
    else
      cbScope := cbScope ++ [(n, b)]
  let aliasParams := aliasParamEntries ctx.paramAliases ctx.paramFields
  let cbCtx : Ctx := { ctx with
    loops := []
    inlineRet := some { binder? := bnd, ty? := ty?, cont := cont, resTy := resTy' }
    inlineLive := live
    wrapParams := true
    direct := if needFailAlias then true else ctx.direct
    fail := if needFailAlias then some `__asyncFail else ctx.fail
    paramTys := ctx.paramTys ++ aliasParams }
  let bodyTerm ← compileBody cbCtx bodyItems cbScope
  if needFailAlias then
    let failId := mkIdent `__asyncFail
    let doneId := mkIdent (ctx.done.getD `__asyncDone)
    `(let $failId : $failTy := fun e => ($doneId).fail e; $bodyTerm)
  else pure bodyTerm

/-- Compile a list of items into the body Term of a state (or an inline continuation). Generates any
continuation states as a side effect. `scope` is the in-scope variables with their bindings. -/
private meta partial def compileBody (ctx : Ctx) (items : List Item) (scope : List (Name × Bind)) : CompileM Term := do
  match items with
  | [] => Macro.throwError "async: a path does not end in `recurse`, a close, or `halt`"
  | .halt :: rest => do
    unless rest.isEmpty do Macro.throwError "async: `halt` must end a path"
    `(pure ())
  | .return_ e :: rest => do
    unless rest.isEmpty do Macro.throwError "async: `return` must end a path"
    match ctx.inlineRet with
    | some ir => inlineReturnTerm ir e
    | none =>
      let some done := ctx.done
        | Macro.throwError "async: `return` needs a result-bearing declaration (`async def … : T`)"
      if ctx.direct then `($(mkIdent done) $(⟨e⟩))
      else `(($(mkIdent done)).done $(⟨e⟩) >>= fun _ => pure ())
  | .throw_ e :: rest => do
    unless rest.isEmpty do Macro.throwError "async: `throw` must end a path"
    match ctx.failTo with
    | some route => jumpToCatch ctx route ⟨e⟩
    | none =>
      if ctx.direct then
        match ctx.fail with
        | some fail => `($(mkIdent fail) $(⟨e⟩))
        | none => Macro.throwError "async: internal: direct callback machine has no fail continuation"
      else match ctx.done with
        | some done => `(($(mkIdent done)).fail $(⟨e⟩) >>= fun _ => pure ())
        | none => `(throw $(⟨e⟩))
  | .callback nm _ _ :: _ =>
    Macro.throwError s!"async: callback declarations are top-level items of the enclosing `async def` — nested `callback {nm}` is not allowed"
  | .finally _ :: _ =>
    Macro.throwError "async: nested `finally` declaration — a finalizer is a top-level item of the enclosing `async def` body"
  | .doTry body errPat handler :: rest => do
    -- The post-try continuation: hoisted into its own state whenever `rest` is present, so
    -- variables bound inside the body or handler cannot capture a name the continuation means.
    let suffix ← match rest with
      | [] => pure []
      | [.contStmt _] => pure rest
      | _ => do
        let idx ← genState ctx rest scope
        pure [.contStmt (← jumpTerm ctx idx (liveNames ctx rest scope))]
    let hIdx ← freshIdx
    let errField := Name.mkSimple s!"__asyncErr{hIdx}"
    -- Replace the caught binder's name in the handler with the handler state's internal field name,
    -- so it never collides with an outer variable of the same name used by the continuation.
    let handler' := match errPatName? errPat with
      | some n => handler.map (renameItem n errField)
      | none => handler
    let hItems ← if (← endsTerminal ctx handler') then pure handler' else pure (handler' ++ suffix)
    let scopeH :=
      (scope.filter (fun (x, _) => x.eraseMacroScopes != errField.eraseMacroScopes)) ++
        [(errField, .typed ctx.raiseTy)]
    let errN := errField.eraseMacroScopes
    let hLive := liveNames ctx hItems scopeH
    let hOther := hLive.filter (fun n => n.eraseMacroScopes != errN)
    let hOtherTys ← hOther.mapM (fun f => do
      let b := (scopeH.lookup f).getD .pureB
      pure (f, ← fieldTypeFor ctx f b hItems))
    let hFieldTys := (errField, ctx.raiseTy) :: hOtherTys
    let hBody ← compileBody ctx hItems scopeH
    let hBody' ← wrapStateBody ctx hFieldTys hBody
    addState { idx := hIdx, fields := hFieldTys, body := hBody' }
    let route : CatchRoute := { idx := hIdx, fields := hOther, types := hOtherTys }
    let bodyItems ← if (← endsTerminal ctx body) then pure body else pure (body ++ suffix)
    let ctxBody := { ctx with failTo := some route }
    compileBody ctxBody bodyItems scope
  | .contStmt t :: rest => do
    unless rest.isEmpty do Macro.throwError "async: internal continuation marker must end a path"
    pure t
  | .recurse :: rest => do
    unless rest.isEmpty do Macro.throwError "async: `recurse` must end a path"
    recurseTerm ctx
  | .pureBind pat ty? e :: rest => do
    unless pat.isIdent do
      Macro.throwError "async: destructuring `let` is not supported yet — bind components separately (e.g. `let out := t.2.1`)"
    let b := match ty? with | some t => Bind.typed t | none => Bind.pureB
    let inner ← compileBody ctx rest (extendScopeB scope (patBoundNames pat) b)
    match ty? with
    | some t => `(let $(⟨pat⟩) : $t := $(⟨e⟩); $inner)
    | none => `(let $(⟨pat⟩) := $(⟨e⟩); $inner)
  | .pureStmt e :: rest => do
    -- A bare statement is an action to perform, as `do` would sequence it — a term-level `let _ :=` would
    -- bind the action as a value and silently never run it.
    let inner ← compileBody ctx rest scope
    `($(⟨e⟩) >>= fun _ => $inner)
  | .await bnd ty? e :: rest => do
    match (← classify ctx e) with
    | .close conn => do
      let tail ← closeTail ctx rest
      match bnd, ty? with
      | some bv, some t =>
        `(LeanIn.Runtime.Io.closeRaw $conn >>= fun ($(mkIdent bv) : $t) => $tail)
      | some bv, none =>
        `(LeanIn.Runtime.Io.closeRaw $conn >>= fun $(mkIdent bv) => $tail)
      -- An unbound close has no outcome channel, so a refusal is loud instead of silently unclosed.
      | none, _ =>
        `(LeanIn.Runtime.Io.closeRaw $conn >>= fun accepted =>
          if accepted then $tail
          else throw (IO.userError "async: the loop refused the connection's close submission"))
    | .opClose ops => do
      let tail ← closeTail ctx rest
      match bnd, ty? with
      | some bv, some t =>
        `(LeanIn.Async.Op.close $ops (fun ($(mkIdent bv) : $t) => $tail))
      | some bv, none =>
        `(LeanIn.Async.Op.close $ops (fun $(mkIdent bv) => $tail))
      | none, _ =>
        `(LeanIn.Async.Op.close $ops (fun accepted =>
          if accepted then $tail
          else throw (IO.userError "async: the loop refused the connection's close submission")))
    | .unknown => Macro.throwError "async: unsupported effect in await"
    | eff => do
      match eff with
      | .spawn push _withAbort awaitWithAbort args res =>
        match ← immediateSpawnJoin? ctx bnd rest with
        | some (joinBnd, joinTy?, rest2) => do
          -- Immediate single-use bound spawn+join: the join continuation consumes the spawn's
          -- `Except ε R` value, so the child's done/fail map into `.ok`/`.error` on the same
          -- continuation through `spawnAwaitWithAbort` and no completion cell is allocated.
          let joinName? := joinBnd.filter (fun n => !n.isAnonymous && n != `_)
          let scopeJoin := scope ++ joinName?.toList.map (fun n =>
            (n, match joinTy? with | some t => .typed t | none => .spawnJoin res))
          let cont ← genCont ctx rest2 scopeJoin
          let kJoin ← match joinName?, joinTy? with
            | some bv, some t => `(fun ($(mkIdent bv) : $t) => $cont)
            | some bv, none => `(fun ($(mkIdent bv) : $res) => $cont)
            | none, some t => `(fun (_ : $t) => $cont)
            | none, none => `(fun (_ : $res) => $cont)
          let args' ← insertLocalAfterConn args
          let argTs := args'.toArray
          let abortId := mkIdent asyncAbortField
          let body ← if ctx.pinnedBody then do
              let cId := mkIdent ctx.conn
              let doneKId ← freshTermIdent ctx
              let failKId ← freshTermIdent ctx
              let compDoneId ← freshTermIdent ctx
              let compFailId ← freshTermIdent ctx
              let failTerm ← typedFailTerm ctx
              `((LeanIn.Runtime.PinnedConn.route $cId).commitStart2 $abortId
                (fun $doneKId $failKId =>
                  $(mkIdent awaitWithAbort) $push $argTs*
                    ({ done := fun $compDoneId => $doneKId (.ok $compDoneId),
                       fail := fun $compFailId => $doneKId (.error $compFailId) } :
                      LeanIn.Async.CompletionOf _ _)
                    $abortId)
                $kJoin $failTerm)
            else do
              let doneValId ← freshTermIdent ctx
              let failErrId ← freshTermIdent ctx
              `($(mkIdent awaitWithAbort) $push $argTs*
                ({ done := fun $doneValId => $kJoin (.ok $doneValId),
                   fail := fun $failErrId => $kJoin (.error $failErrId) } :
                  LeanIn.Async.CompletionOf _ _)
                $abortId)
          match ty? with
          | some t => `(have _ : $t = LeanIn.Runtime.RawCell $res := rfl; $body)
          | none => pure body
        | none => do
          let scope' := scope ++ bnd.toList.map (fun n =>
            (n, match ty? with | some t => .typed t | none => resultBind scope eff))
          let cont ← genCont ctx rest scope'
          suspendTerm ctx eff bnd ty? cont
      | .callback cb resTy _ =>
        let scope' := scope ++ bnd.toList.map (fun n =>
          (n, match ty? with | some t => .typed t | none => resultBind scope eff))
        let cont ← genCont ctx rest scope'
        if ctx.inlineCallbacks.contains cb then
          compileInlineCallback ctx cb resTy bnd ty? cont rest scope
        else suspendTerm ctx eff bnd ty? cont
      | _ =>
        let scope' := scope ++ bnd.toList.map (fun n =>
          (n, match ty? with | some t => .typed t | none => resultBind scope eff))
        let cont ← genCont ctx rest scope'
        suspendTerm ctx eff bnd ty? cont
  | .if_ c t e :: rest => do
    let cont? ← hoistCont ctx rest scope
    let suffix := cont?.toList
    let thenT ← compileBody ctx (if (← endsTerminal ctx t) then t else t ++ suffix) scope
    let elseT ← compileBody ctx (if (← endsTerminal ctx e) then e else e ++ suffix) scope
    `(if $(⟨c⟩) then $thenT else $elseT)
  | .match_ s arms :: rest => do
    let cont? ← hoistCont ctx rest scope
    let suffix := cont?.toList
    let armTerms ← arms.toArray.mapM (fun (nd, body) => do
      let armScope := extendScope scope (patBoundNames (nd.getArg 1))
      let t ← compileBody ctx (if (← endsTerminal ctx body) then body else body ++ suffix) armScope
      -- Rebuild the alternative as a term-level `matchAlt`, reusing the pattern (arg 1) verbatim and
      -- replacing only the body (arg 3) with the compiled continuation (a term, where the do-body was).
      match nd with
      | .node info _ args =>
        if args.size ≥ 4 then
          let newAlt : Syntax := .node info `Lean.Parser.Term.matchAlt (args.set! 3 t.raw)
          pure (⟨newAlt⟩ : TSyntax `Lean.Parser.Term.matchAlt)
        else Macro.throwError "async: malformed match alternative"
      | _ => Macro.throwError "async: malformed match alternative")
    let scrut : Term := ⟨s⟩
    `(match $scrut:term with $armTerms:matchAlt*)
  | .while_ c body :: rest => do
    -- L is the loop head; R is the code after the loop, which is also `break`'s target. L's body is
    -- `if c then (body; goto L) else goto R`, so a false condition falls through to R and a `break` jumps there.
    let lIdx ← freshIdx
    let rIdx ← freshIdx
    let all : List Item := .while_ c body :: rest
    let loopScope := liveScope ctx all scope
    let loopNames := loopScope.map (·.1)
    let loopFields ← loopScope.mapM (fun (n, b) => do pure (n, ← fieldTypeFor ctx n b all))
    let restScope := liveScope ctx rest scope
    let restNames := restScope.map (·.1)
    let restFields ← restScope.mapM (fun (n, b) => do pure (n, ← fieldTypeFor ctx n b rest))
    let restBody ← compileBody ctx rest restScope
    let restBody' ← wrapStateBody ctx restFields restBody
    addState { idx := rIdx, fields := restFields, body := restBody' }
    let ctx' := { ctx with
      loops := { head := lIdx, headFields := loopNames, exit := rIdx, exitFields := restNames } :: ctx.loops }
    let thenT ← compileBody ctx' (if (← endsTerminal ctx body) then body else body ++ [.goto lIdx loopNames]) loopScope
    let elseT ← jumpTerm ctx rIdx restNames
    let loopBody ← `(if $(⟨c⟩) then $thenT else $elseT)
    let loopBody' ← wrapStateBody ctx' loopFields loopBody
    addState { idx := lIdx, fields := loopFields, body := loopBody' }
    jumpTerm ctx lIdx loopNames
  | .for_ x xs body :: rest => do
    -- Desugar to a counted loop: `let i := 0; let n := xs.size; while i < n do { let x := xs[i]!; body; i := i+1 }`.
    let i := mkIdent `__for_i
    let n := mkIdent `__for_n
    let natT : Term := ⟨mkIdent `Nat⟩
    let elem ← `(($(⟨xs⟩))[$i]!)
    -- A `continue` at this body's own level still owes the increment, so it is rewritten to take it; a
    -- terminal body (`halt`, `break`, a close) takes no increment after it at all.
    let incT ← `($i + 1)
    let body := incContinues i incT body
    let update ← if (← endsTerminal ctx body) then pure [] else pure [.pureBind i none incT]
    let inner : List Item :=
      [.pureBind x none elem] ++ body ++ update
    let whileItem := .while_ (← `($i < $n)) inner
    let setup : List Item :=
      [ .pureBind i (some natT) (← `(0)),
        .pureBind n (some natT) (← `(($(⟨xs⟩)).size)) ]
    compileBody ctx (setup ++ [whileItem] ++ rest) scope
  | .break_ :: rest => do
    unless rest.isEmpty do Macro.throwError "async: `break` must end a path"
    match ctx.loops with
    | l :: _ => jumpTerm ctx l.exit l.exitFields
    | [] => Macro.throwError "async: `break` used outside a `while`"
  | .continue_ :: rest => do
    unless rest.isEmpty do Macro.throwError "async: `continue` must end a path"
    match ctx.loops with
    | l :: _ => jumpTerm ctx l.head l.headFields
    | [] => Macro.throwError "async: `continue` used outside a `while`"
  | .goto idx args :: rest => do
    unless rest.isEmpty do Macro.throwError "async: an internal `goto` must end a path"
    jumpTerm ctx idx args

/-- The continuation after an `await`: inline pures+`recurse`/a hoisted marker; otherwise a new state. -/
private meta partial def genCont (ctx : Ctx) (rest : List Item) (scope : List (Name × Bind)) : CompileM Term := do
  match rest with
  | [] => Macro.throwError "async: an `await` has no continuation"
  | [.contStmt t] => pure t
  | _ =>
    if hasAwait rest then
      let idx ← genState ctx rest scope
      jumpTerm ctx idx (liveNames ctx rest scope)
    else
      -- pures + `recurse` (or a lone terminal): inline them.
      compileBody ctx rest scope

/-- Hoist the items after a control-flow item into a shared continuation state (so converging paths compile
once). Returns a `.contStmt` marker naming it, or `none` when there is no rest. -/
private meta partial def hoistCont (ctx : Ctx) (rest : List Item) (scope : List (Name × Bind)) : CompileM (Option Item) := do
  match rest with
  | [] => pure none
  | _ =>
    if hasAwait rest then
      let idx ← genState ctx rest scope
      pure (some (.contStmt (← jumpTerm ctx idx (liveNames ctx rest scope))))
    else
      pure (some (.contStmt (← compileBody ctx rest scope)))

/-- Generate a new state for `rest` (a continuation that suspends), returning its index. The state's fields
are the in-scope variables used in `rest`. -/
private meta partial def genState (ctx : Ctx) (rest : List Item) (scope : List (Name × Bind)) : CompileM Nat := do
  let idx ← freshIdx
  let fieldTys ← liveNames ctx rest scope |>.mapM (fun f => do
    let b := scope.lookup f |>.getD .pureB
    pure (f, ← fieldTypeFor ctx f b rest))
  let body ← compileBody ctx rest (liveScope ctx rest scope)
  let body' ← wrapStateBody ctx fieldTys body
  addState { idx := idx, fields := fieldTys, body := body' }
  pure idx

/-- The in-scope variables used in `rest` (the live fields). Compared scope-free: the threaded parameter
declared in the signature and the same name used in the body can carry different macro scopes, which would
otherwise drop a genuinely live variable from a state's fields. -/
private meta partial def liveNames (ctx : Ctx) (rest : List Item) (scope : List (Name × Bind)) : List Name :=
  let usedRaw := (usedInItems ctx.callbacks rest).map (·.eraseMacroScopes) ++
    ctx.inlineLive.map (·.eraseMacroScopes)
  -- A use of a renamed parameter alias is a use of the authored parameter it aliases.
  let used := usedRaw ++ (ctx.paramAliases.filterMap fun (p, a) =>
    if usedRaw.contains a.eraseMacroScopes then some p.eraseMacroScopes else none)
  -- The fresh parameter aliases are rebound at each state's entry and are not state fields.
  let aliases := ctx.paramAliases.map (fun (_, a) => a.eraseMacroScopes)
  -- A catch handler's live fields are needed by any state inside the try extent: a throw or an await's
  -- fail slot there jumps to the handler entry carrying them.
  let routed := match ctx.failTo with
    | some route => route.fields.map (fun (n : Name) => n.eraseMacroScopes)
    | none => []
  -- A name mentioned in a parameter or catch-route type stays live as a field so dependent field types
  -- remain in scope even when the state body never uses the value.
  let termRefs (t : Term) : List Name :=
    (syntaxIdents t.raw).map (·.eraseMacroScopes)
  let typeRefs : List Name :=
    (ctx.paramTys.flatMap fun (_, t) => termRefs t) ++
    ((ctx.failTo.map fun r => r.types.flatMap fun (_, t) => termRefs t).getD [])
  -- A threaded field stays live when the family can `recurse` to state 0 (which receives every threaded
  -- field), when it is an internal continuation, or when a type term needs it; with pruning enabled and
  -- without `recurse`, an otherwise unused capture is dead in this state and dropped.
  let keepAllThreaded := !ctx.pruneDead || ctx.mayRecurse
  let threadedIs (n : Name) : Bool :=
    ctx.threaded.any (fun t => t.eraseMacroScopes == n.eraseMacroScopes)
  let threadedLive (n : Name) : Bool :=
    let nm := n.eraseMacroScopes
    threadedIs n &&
      (keepAllThreaded || typeRefs.contains nm ||
       ctx.alwaysThreaded.any (fun t => t.eraseMacroScopes == nm))
  let baseLive := scope.filter (fun (n, _) =>
      !aliases.contains n.eraseMacroScopes &&
      (threadedLive n || used.contains n.eraseMacroScopes ||
       routed.contains n.eraseMacroScopes)) |>.map (·.1)
  let scopeNames := scope.map (fun (n, _) => n.eraseMacroScopes)
  -- Close the live set over names mentioned in the types of live fields (an ascription may mention a
  -- threaded parameter or another local), so every carried field's type remains expressible.
  let rec closeTypes (fuel : Nat) (ls : List Name) : List Name :=
    match fuel with
    | 0 => ls
    | fuel' + 1 =>
      let extra := ls.flatMap fun n =>
        let nm := n.eraseMacroScopes
        match scope.find? (fun (m, _) => m.eraseMacroScopes == nm) with
        | none => []
        | some (_, b) =>
          match bindTypeTerm? b with
          | none => []
          | some ty =>
            (termRefs ty).filter fun r =>
              scopeNames.contains r && !aliases.contains r && !ls.contains r
      let ls' := ls ++ extra
      if extra.isEmpty then ls else closeTypes fuel' ls'
  let live := if !ctx.pruneDead then baseLive else closeTypes 64 baseLive
  scope.filter (fun (n, _) => live.contains n) |>.map (·.1)

/-- The scope restricted to the variables live into `rest`. -/
private meta partial def liveScope (ctx : Ctx) (rest : List Item) (scope : List (Name × Bind)) : List (Name × Bind) :=
  let live := liveNames ctx rest scope
  scope.filter (fun (n, _) => live.contains n)
end

/-- `async def name (c : C) (x : T) … : R := do …` — a result-bearing machine. An optional doc comment
and `private` or `public` visibility modifier may precede it; the modifier applies to this declaration and
every generated declaration (`name.St`, `name.step`, `name.run`, the internal `name.runWithAbort`, the internal `name.spawnWithAbort`, the internal `name.spawnAwaitWithAbort`, the entry `name`, `name.spawn`, `name.spawnAwait`),
while an unmodified declaration keeps its ambient module/`public section` visibility. Its raise type `ε` is
`IO.Error` by default, or the type of the optional `raises E` clause; the generated entry `name` returns
`Task.EAsync ε R`, its internal runner keeps the explicit `CompletionOf ε R` parameter, and `return e`
delivers `.ok e`. Every generated declaration carries `[IntoRaise ε] [OutOfRaise ε]` uniformly:
`IntoRaise` maps raw `IO.Error` failures (raw effects and awaited operations) into the machine's raise
channel once, and `OutOfRaise` covers a `VM.runAsync` await whose typed raise leaves as an `IO.Error` at
the await site. Every generated state carries the internal completion `__asyncDone : CompletionOf ε R` and
abort destination `__asyncAbort : LeanIn.Async.AbortDestination` beside the authored parameters; the public
`run` seeds `AbortDestination.unscoped`, the internal `runWithAbort` takes the caller's destination, and a
direct machine-call await inherits it. A compiled `Op.read`/`Op.send`/`Op.sendAll` transport failure invokes
`__asyncAbort` directly instead of the typed fail channel or a catch-handler jump, while the generated
`spawnWithAbort`/`spawnAwaitWithAbort` runners take the caller's destination so compiled `spawn`/`spawnAwait`
calls inherit it (the public `spawn`/`spawnAwait` keep their signatures and seed `unscoped` for direct
callers). A machine-call await shares the caller's raise type (one raise type per machine family); a
callee declaring a different raise type is refused at the await. A `try body catch e => handler` do-item catches a `throw`, or the failure delivered to an await's fail slot, raised inside its body extent: the handler runs with the caught error (of the machine's raise type `ε`) and the machine then continues after the `try`;
a throw in the handler re-raises to the enclosing fail channel, and nested `try`s shadow the outer extent within their body. A `throw` in a `close` tail stays terminal and is not caught. -/
syntax (docComment)? (visibility)? "async " "def " ident " (" ident " : " term ")" bracketedBinder* " : " term
  (" raises " term)? " := " doSeq : command

elab_rules : command
  | `($[$doc?:docComment]? $[$vis?:visibility]? async def $n:ident ( $c:ident : $cty:term ) $params:bracketedBinder* : $res:term
        $[raises $raiseArg:term]? := $body:doSeq) => do
  let threadedInfo ← params.toList.mapM fun p =>
    match p.raw with
    | `(bracketedBinder| ( $x:ident : $ty:term )) => pure (x.getId.eraseMacroScopes, (ty : Term))
    | _ => throwError "async: parameters must be `(x : T)`"
  let authoredInfo := threadedInfo
  let authored := authoredInfo.map (·.1)
  let doneName := `__asyncDone
  let abortName := asyncAbortField
  let raiseTy : Term ← match raiseArg with
    | some t => pure t
    | none => `(IO.Error)
  let doneTy ← `(LeanIn.Async.CompletionOf $raiseTy $res)
  let abortTy ← `(LeanIn.Async.AbortDestination)
  let threadedInfo := authoredInfo ++ [(doneName, doneTy), (abortName, abortTy)]
  let threaded := threadedInfo.map (·.1)
  let failName := `__asyncFail
  let visKind ← Lean.Elab.elabVisibility vis?
  let scopeInfo ← Lean.Elab.Command.getScope
  let envNow ← Lean.getEnv
  let inferredPublic := Lean.Elab.Visibility.isInferredPublic envNow visKind
  let declExported : Bool :=
    match vis? with
    | none => if envNow.header.isModule then scopeInfo.isPublic else true
    | some _ => inferredPublic
  let options ← Lean.getOptions
  let reportInlining : Bool := Lean.Option.get options LeanIn.Async.reportInlining
  let computedInliningOn : Bool := Lean.Option.get options LeanIn.Async.computedInlining
  let mergeBound : Nat := Lean.Option.get options LeanIn.Async.mergeBound
  let pruneDeadCaptures : Bool := Lean.Option.get options LeanIn.Async.pruneDeadCaptures
  let items ← Lean.Elab.liftMacroM (parseItems body)
  let (cbDecls, itemsNoCb) := splitCallbacks items
  let (finDecls, parentItems) := splitFinally itemsNoCb
  let finBody? : Option (List Item) := finDecls.head?.map (·.body)
  if finDecls.length > 1 then
    throwError s!"async: duplicate finalizer in `async def` `{n.getId}` — an `async def` may declare at most one top-level `finally` item"
  if let some _ := firstFinallyInItems parentItems then
    throwError s!"async: nested `finally` in `async def` `{n.getId}` — a `finally` declaration is a top-level item of the enclosing `async def` body; it cannot appear inside control flow, a callback or another finalizer"
  for cb in cbDecls do
    if let some _ := firstFinallyInItems cb.body then
      throwError s!"async: nested `finally` in `async def` `{n.getId}` — a `finally` declaration is a top-level item of the enclosing `async def` body; it cannot appear inside control flow, a callback or another finalizer"
  for fd in finDecls do
    if let some _ := firstFinallyInItems fd.body then
      throwError s!"async: nested `finally` in `async def` `{n.getId}` — a `finally` declaration is a top-level item of the enclosing `async def` body; it cannot appear inside control flow, a callback or another finalizer"
  for fd in finDecls do
    if let some nm := firstCallbackInItems fd.body then
      throwError s!"async: callback `{nm}` cannot be declared inside the `finally` of `async def` `{n.getId}` — a finalizer cannot declare callbacks; declare `callback {nm}` at the enclosing body's top level"
  if let some nm := firstCallbackInItems parentItems then
    throwError s!"async: callback declarations are top-level items of the enclosing `async def` — nested `callback {nm}` is not allowed"
  for cb in cbDecls do
    if let some nm := firstCallbackInItems cb.body then
      throwError s!"async: callback declarations are top-level items of the enclosing `async def` — nested `callback {nm}` is not allowed"
  let mut seenCb : List Name := []
  for cb in cbDecls do
    if seenCb.contains cb.name then
      throwError s!"async: duplicate callback `{cb.name}` — callback names must be unique in the enclosing `async def`"
    seenCb := cb.name :: seenCb
  let cbNames := cbDecls.map (·.name)
  let connName := c.getId.eraseMacroScopes
  let authoredNames := authoredInfo.map (·.1)
  let parentLocals := boundNamesInItems parentItems
  let rawFree : List (CallbackDecl × FreeInfo) := cbDecls.map fun cb =>
    let bodyFi := freeInfoItems [] cb.body
    let resFi := freeInfoTerm [] cb.resTy.raw
    (cb, { names := resFi.names ++ bodyFi.names, refs := resFi.refs ++ bodyFi.refs })
  for (cb, fi) in rawFree do
    for ids in fi.refs do
      match ids with
      | [nm] =>
        unless cbNames.contains nm do
          throwError s!"async: unknown callback `{nm}` — no `callback {nm}` declaration in this `async def`"
      | ids =>
        let given := String.intercalate " " (ids.map fun n => n.toString)
        throwError s!"async: callback invocation `callback {given}` in callback `{cb.name}` takes no arguments — await `(callback <name>)` only; captures are implicit parameters"
    for nm in fi.names do
      if !authoredNames.contains nm && nm != connName && parentLocals.contains nm then
        throwError s!"async: callback `{cb.name}` captures enclosing local `{nm}` — this cut captures only the enclosing declaration's authored parameters"
  let paramTypeDeps (nm : Name) : List Name :=
    match authoredInfo.find? (fun (p, _) => p == nm) with
    | some (_, ty) => authoredNames.filter (fun q => (freeInfoTerm [] ty.raw).names.contains q)
    | none => []
  let finFi? : Option FreeInfo := finBody?.map fun b => freeInfoItems [] b
  if let some fi := finFi? then
    for ids in fi.refs do
      match ids with
      | [nm] =>
        if cbNames.contains nm then
          throwError s!"async: finalizer in `async def` `{n.getId}` cannot invoke callback `{nm}` — a finalizer compiles to its own machine family and does not invoke enclosing callbacks"
        else
          throwError s!"async: unknown callback `{nm}` — no `callback {nm}` declaration in this `async def`"
      | ids =>
        let given := String.intercalate " " (ids.map fun n => n.toString)
        throwError s!"async: callback invocation `callback {given}` in the finalizer of `async def` `{n.getId}` takes no arguments — await `(callback <name>)` only"
    for nm in fi.names do
      if !authoredNames.contains nm && nm != connName && parentLocals.contains nm then
        throwError s!"async: finalizer in `async def` `{n.getId}` captures enclosing local `{nm}` — a finalizer captures only the carried connection and the enclosing declaration's authored parameters"
  let directCaps : List (Name × List Name) := rawFree.map fun (cb, fi) =>
    (cb.name, authoredNames.filter (fun p => fi.names.contains p && p != connName))
  let cbRefs : List (Name × List Name) := rawFree.map fun (cb, fi) =>
    (cb.name, fi.refs.filterMap fun ids => match ids with | [nm] => some nm | _ => none)
  let capsClosed := closeCallbackCaps paramTypeDeps cbRefs directCaps
  let finDirectCaps : List (Name × List Name) :=
    match finFi? with
    | some fi => [(`finally, authoredNames.filter fun p => fi.names.contains p && p != connName)]
    | none => []
  let finCapsClosed := closeCallbackCaps paramTypeDeps [] finDirectCaps
  let finCapNames : List Name :=
    match finBody?, finFi? with
    | some _, some _ =>
        ((finCapsClosed.find? (fun (n, _) => n == `finally)).map (fun x => x.2)).getD []
    | _, _ => []
  let finCaptures : List (Name × Term) :=
    authoredInfo.filter (fun (p, _) => finCapNames.contains p && p != connName)
  let cbSigs : List CallbackSig := cbDecls.map fun cb =>
    let capNames := ((capsClosed.find? (fun (n, _) => n == cb.name)).map (fun x => x.2)).getD []
    let captures := authoredInfo.filter (fun (p, _) => capNames.contains p && p != connName)
    { name := cb.name, resTy := cb.resTy, captures := captures }
  let curNs ← Lean.getCurrNamespace
  let declId := n.getId.eraseMacroScopes
  let declNameFull : Name := if curNs.isAnonymous then declId else curNs ++ declId
  let declDisplay := declNameFull.toString
  let cbBodies : List (Name × List Item) := cbDecls.map (fun cb => (cb.name, cb.body))
  let taken : List Name :=
    authoredNames ++ [connName, asyncLocalField] ++ threaded ++
      (parentItems.flatMap itemIdents) ++
      (cbDecls.flatMap fun cb => syntaxIdents cb.resTy.raw ++ cb.body.flatMap itemIdents) ++
      (finDecls.flatMap fun fd => fd.body.flatMap itemIdents)
  let (paramAliases, _) := chooseParamAliases taken authoredInfo
  let pinnedBody ← isPinnedConnType cty
  let ctx : Ctx := { name := n.getId, conn := c.getId, pinnedBody := pinnedBody, done := some doneName,
                     threaded := threaded,
                     paramTys := threadedInfo, env := ← Lean.getEnv, ns := curNs,
                     sourceNames := taken ++ [doneName, failName, abortName],
                     raiseTy := raiseTy, parent := declId, callbacks := cbSigs,
                     callbackBodies := cbBodies, paramAliases := paramAliases,
                     pruneDead := pruneDeadCaptures, mayRecurse := hasRecurse parentItems,
                     alwaysThreaded := [doneName, abortName] }
  let callChecks ← Lean.Elab.liftMacroM (machineCallChecks ctx parentItems)
  if !callChecks.isEmpty then
    Lean.Elab.Command.liftTermElabM do
      let callerE ← match raiseArg with
        | some t => Lean.Elab.Term.elabType t
        | none => pure (mkConst ``IO.Error)
      for (callee, calleeE) in callChecks do
        unless ← Lean.Meta.isDefEq callerE calleeE do
          let callerS ← Lean.Meta.ppExpr callerE
          let calleeS ← Lean.Meta.ppExpr calleeE
          throwError s!"async: machine-call await `{callee}` crosses raise types: `{n.getId}` raises \
            `{callerS}` while the callee raises `{calleeS}` — a machine-call await shares the caller's \
            completion and so requires one raise type per machine family; cross families through the \
            value channel (`Task.EAsync` / `attempt`) instead"
  let cbCallChecks ← cbDecls.mapM fun cb => do
    let cs ← Lean.Elab.liftMacroM (machineCallChecks ctx cb.body)
    pure (cb, cs)
  if cbCallChecks.any (fun (_, cs) => !cs.isEmpty) then
    Lean.Elab.Command.liftTermElabM do
      let callerE ← match raiseArg with
        | some t => Lean.Elab.Term.elabType t
        | none => pure (mkConst ``IO.Error)
      for (cb, cs) in cbCallChecks do
        for (callee, calleeE) in cs do
          unless ← Lean.Meta.isDefEq callerE calleeE do
            let callerS ← Lean.Meta.ppExpr callerE
            let calleeS ← Lean.Meta.ppExpr calleeE
            throwError s!"async: callback `{cb.name}` in `async def `{n.getId}`` awaits machine `{callee}` with a different raise type: the enclosing declaration raises `{callerS}` while the callee raises `{calleeS}` — a callback shares the enclosing machine family's raise type and a differing raise type is refused"
  let finCallChecks ← match finBody? with
    | some fb => Lean.Elab.liftMacroM (machineCallChecks ctx fb)
    | none => pure []
  if !finCallChecks.isEmpty then
    Lean.Elab.Command.liftTermElabM do
      let callerE ← match raiseArg with
        | some t => Lean.Elab.Term.elabType t
        | none => pure (mkConst ``IO.Error)
      for (callee, calleeE) in finCallChecks do
        unless ← Lean.Meta.isDefEq callerE calleeE do
          let callerS ← Lean.Meta.ppExpr callerE
          let calleeS ← Lean.Meta.ppExpr calleeE
          throwError s!"async: finalizer in `async def` `{n.getId}` awaits machine `{callee}` with a different raise type: the enclosing declaration raises `{callerS}` while the callee raises `{calleeS}` — a finalizer shares the enclosing machine family's raise type and a differing raise type is refused"
  let initScope : List (Name × Bind) := threadedInfo.map (fun (x, ty) => (x, .threaded ty))
  let s0fields := threadedInfo.map (fun (x, ty) => (x, ty))
  let order ← match callbackOrder? cbNames cbRefs with
    | some o => pure o
    | none =>
      let names := String.intercalate ", " (cbNames.map fun nm => "`" ++ nm.toString ++ "`")
      throwError s!"async: callback invocation forms a cycle among {names} — a callback cannot invoke itself directly or through another callback"
  -- The syntactic uses of each callback declaration across the enclosing body and every callback body.
  let parentUses := callbackUsesInItems parentItems
  let cbUsesOf (nm : Name) : Nat :=
    parentUses.count nm +
      (cbDecls.map fun cb => (callbackUsesInItems cb.body).count nm).foldl (fun a b => a + b) 0
  -- Compile each callback family in isolation in dependency order, deciding its policy: the counted unit
  -- is one callback declaration, uses are syntactic invocation sites, exported callbacks are roots kept,
  -- and `recurse`/`halt` callbacks stay separate.
  let mut inlineDecided : List Name := []
  let mut policyEntries : List (Name × Nat × Nat × String × String) := []
  let mut keptStates : List (Name × List GenState) := []
  for nm in order do
    let cb ← match cbDecls.find? (fun cb => cb.name == nm) with
      | some cb => pure cb
      | none => throwError s!"async: internal: missing callback `{nm}`"
    let sig ← match cbSigs.find? (fun sig => sig.name == nm) with
      | some sig => pure sig
      | none => throwError s!"async: internal: missing signature for callback `{nm}`"
    let cbFull := declId ++ cb.name
    let doneDirectTy ← `($(sig.resTy) → IO Unit)
    let failDirectTy ← `($raiseTy → IO Unit)
    let cbThreadedInfo :=
      sig.captures ++ [(doneName, doneDirectTy), (failName, failDirectTy), (abortName, abortTy)]
    let reach := inlineReachable inlineDecided cbBodies cb.body
    let cbCtx : Ctx := { name := cbFull, conn := c.getId, pinnedBody := ctx.pinnedBody,
                         done := some doneName, fail := some failName,
                         direct := true, threaded := cbThreadedInfo.map (·.1),
                         paramTys := cbThreadedInfo ++ aliasParamEntries paramAliases sig.captures,
                         env := ctx.env, ns := curNs,
                         sourceNames := taken ++ [doneName, failName, abortName],
                         raiseTy := raiseTy, parent := declId,
                         callbacks := cbSigs, callbackBodies := cbBodies,
                         inlineCallbacks := reach, wrapParams := !reach.isEmpty,
                         paramFields := sig.captures, paramAliases := paramAliases,
                         pruneDead := pruneDeadCaptures, mayRecurse := hasRecurse cb.body,
                         alwaysThreaded := [doneName, failName, abortName] }
    let cbInitScope := cbThreadedInfo.map (fun (x, ty) => (x, .threaded ty))
    let cbS0 := cbThreadedInfo.map (fun (x, ty) => (x, ty))
    let act : CompileM Unit := do
      let bodyT ← compileBody cbCtx cb.body cbInitScope
      let bodyT' ← wrapStateBody cbCtx cbS0 bodyT
      addState { idx := 0, fields := cbS0, body := bodyT' }
    let ((), (_cbN, cbStatesRev, _ik)) ← Lean.Elab.liftMacroM (act.run (1, [], 0))
    let cbStates := cbStatesRev.reverse
    let statesCount := cbStates.length
    let uses := cbUsesOf nm
    let (decision, reason) :=
      if !computedInliningOn then ("keep", "policy-disabled")
      else if declExported then ("keep", "exported-root")
      else if uses != 1 then ("keep", "multi-use")
      else if hasUnsafeTerminator cb.body then ("keep", "unsafe-terminator")
      else if mergeBound != 0 && statesCount > mergeBound then ("keep", "merge-bound-exceeded")
      else ("inline", "single-use-local")
    if decision == "inline" then
      inlineDecided := inlineDecided ++ [nm]
    else
      keptStates := keptStates ++ [(nm, cbStates)]
    policyEntries := policyEntries ++ [(nm, statesCount, uses, decision, reason)]
  if reportInlining then
    let exportedRoots := if declExported then cbDecls.map (fun cb => (declNameFull ++ cb.name).toString) else []
    let rootsStr := if exportedRoots.isEmpty then "-" else String.intercalate "," exportedRoots
    let graphLine := s!"async-inlining|kind=graph|decl={declDisplay}|unit=callback-declaration|roots={rootsStr}|nodes={cbDecls.length}"
    Lean.logInfo m!"{graphLine}"
    for cb in cbDecls do
      let sig := (cbSigs.find? (fun s => s.name == cb.name)).getD
        { name := cb.name, resTy := cb.resTy, captures := [] }
      let caps := sig.captures.map (fun (p, _) => p.toString)
      let capsStr := if caps.isEmpty then "-" else String.intercalate "," caps
      let statesCount := match policyEntries.find? (fun e => e.1 == cb.name) with
        | some (_, sc, _, _, _) => sc
        | none => 0
      let nodeStr := (declNameFull ++ cb.name).toString
      let exportedStr := if declExported then "true" else "false"
      let nodeLine := s!"async-inlining|kind=node|decl={declDisplay}|node={nodeStr}|uses={cbUsesOf cb.name}|exported={exportedStr}|states={statesCount}|captures={capsStr}"
      Lean.logInfo m!"{nodeLine}"
    for (nm, statesCount, _, decision, reason) in policyEntries do
      let nodeStr := (declNameFull ++ nm).toString
      let boundStr := if mergeBound == 0 then "unbounded" else toString mergeBound
      let policyLine := s!"async-inlining|kind=policy|decl={declDisplay}|node={nodeStr}|decision={decision}|reason={reason}|bound={boundStr}|merge={statesCount}"
      Lean.logInfo m!"{policyLine}"
  -- Compile the finalizer family, when present, as its own direct-continuation machine family. It is
  -- always kept (never inlined by callback policy) and is emitted before the enclosing declarations.
  let finStates? : Option (List GenState) ← match finBody? with
    | none => pure none
    | some fb =>
      let doneDirectTy ← `(Unit → IO Unit)
      let failDirectTy ← `($raiseTy → IO Unit)
      let finThreadedInfo :=
        finCaptures ++ [(doneName, doneDirectTy), (failName, failDirectTy), (abortName, abortTy)]
      let finCtx : Ctx :=
        { name := declId ++ `finally, conn := c.getId, pinnedBody := ctx.pinnedBody,
          done := some doneName, fail := some failName, direct := true,
          threaded := finThreadedInfo.map (·.1),
          paramTys := finThreadedInfo,
          env := ctx.env, ns := curNs,
          sourceNames := taken ++ [doneName, failName, abortName],
          raiseTy := raiseTy, parent := declId,
          callbacks := cbSigs, callbackBodies := cbBodies, inlineCallbacks := [],
          wrapParams := false, paramFields := finCaptures, paramAliases := paramAliases,
          pruneDead := pruneDeadCaptures, mayRecurse := hasRecurse fb,
          alwaysThreaded := [doneName, failName, abortName] }
      let finInitScope := finThreadedInfo.map (fun (x, ty) => (x, .threaded ty))
      let finS0 := finThreadedInfo.map (fun (x, ty) => (x, ty))
      let act : CompileM Unit := do
        let bodyT ← compileBody finCtx fb finInitScope
        let bodyT' ← wrapStateBody finCtx finS0 bodyT
        addState { idx := 0, fields := finS0, body := bodyT' }
      let ((), (_finN, finStatesRev, _finK)) ← Lean.Elab.liftMacroM (act.run (1, [], 0))
      pure (some finStatesRev.reverse)
  let parentReach := inlineReachable inlineDecided cbBodies parentItems
  let rawSpecializeOn ←
    Lean.Elab.liftMacroM (rawSpecializable ctx (!cbDecls.isEmpty) (finBody?.isSome) parentItems)
  let parentCtx : Ctx := { ctx with
    paramTys := threadedInfo ++ aliasParamEntries paramAliases authoredInfo
    inlineCallbacks := parentReach
    wrapParams := !parentReach.isEmpty
    paramFields := authoredInfo
    rawSpecialize := rawSpecializeOn }
  let compileAct : CompileM Unit := do
    let bodyT ← compileBody parentCtx parentItems initScope
    let bodyT' ← wrapStateBody parentCtx s0fields bodyT
    addState { idx := 0, fields := s0fields, body := bodyT' }
  let ((), (_n, statesRev, _nk)) ← Lean.Elab.liftMacroM (compileAct.run (1, [], 0))
  let allStates := statesRev.reverse
  let keptOrder := order.filter (fun nm => !inlineDecided.contains nm)
  let orderedCbs ← keptOrder.mapM fun nm => do
    let cb ← match cbDecls.find? (fun cb => cb.name == nm) with
      | some cb => pure cb
      | none => throwError s!"async: internal: missing callback `{nm}`"
    let sig ← match cbSigs.find? (fun sig => sig.name == nm) with
      | some sig => pure sig
      | none => throwError s!"async: internal: missing signature for callback `{nm}`"
    let states ← match keptStates.find? (fun (n, _) => n == nm) with
      | some (_, ss) => pure ss
      | none => throwError s!"async: internal: missing compiled callback `{nm}`"
    pure (cb, sig, states)
  -- Emit the callback families before the enclosing declarations so the enclosing body's direct calls
  -- resolve to them.
  for (cb, sig, cbStates) in orderedCbs do
    let cbFull := (n.getId.eraseMacroScopes ++ cb.name)
    let cbSn := mkIdent ((cbFull ++ `St).eraseMacroScopes)
    let cbStepn := mkIdent ((cbFull ++ `step).eraseMacroScopes)
    let cbRunn := mkIdent ((cbFull ++ `run).eraseMacroScopes)
    let cbCtors ← cbStates.toArray.mapM (fun st => do
      let binders ← st.fields.toArray.mapM (fun (f, ty) => `(bracketedBinder| ($(mkIdent f) : $ty)))
      `(Lean.Parser.Command.ctor| | $(stLocalName st.idx):ident $binders*))
    let cbIndCmd ← `($[$vis?:visibility]? inductive $cbSn:ident where
      $[$cbCtors]*)
    Lean.Elab.Command.elabCommand cbIndCmd
    let cbAlts ← cbStates.toArray.mapM (fun st => do
      let pats := st.fields.toArray.map (fun (f, _) => (mkIdent f : Term))
      let cn := stLocalName st.idx
      let patTerm ← if pats.isEmpty then `(.$cn) else `(.$cn $pats*)
      `(matchAltExpr| | $patTerm => $(st.body)))
    let cbStepCmd ← `($[$vis?:visibility]? partial def $cbStepn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) : $cbSn → IO Unit :=
      fun st => match st with
        $cbAlts:matchAlt*)
    Lean.Elab.Command.elabCommand cbStepCmd
    let capBinders ← sig.captures.toArray.mapM (fun (x, t) => `(bracketedBinder| ($(mkIdent x) : $t)))
    let doneDirectTy ← `($(sig.resTy) → IO Unit)
    let failDirectTy ← `($raiseTy → IO Unit)
    let capArgs := sig.captures.toArray.map (fun (x, _) => (mkIdent x : Term))
    let cbS0App ← `($(stIdent cbFull 0) $capArgs* $(mkIdent doneName) $(mkIdent failName) $(mkIdent abortName))
    let cbRunCmd ← `($[$vis?:visibility]? def $cbRunn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $capBinders*
        ($(mkIdent doneName) : $doneDirectTy)
        ($(mkIdent failName) : $failDirectTy) ($(mkIdent abortName) : $abortTy) : IO Unit :=
      $cbStepn $(mkIdent c.getId) $(mkIdent asyncLocalField) $cbS0App)
    Lean.Elab.Command.elabCommand cbRunCmd
  -- Emit the finalizer family before the enclosing declarations, in the style of a kept callback family:
  -- captures in authored order, then the direct done/fail/abort continuations.
  if let some finStates := finStates? then
    let finFull := declId ++ `finally
    let finSn := mkIdent ((finFull ++ `St).eraseMacroScopes)
    let finStepn := mkIdent ((finFull ++ `step).eraseMacroScopes)
    let finRunn := mkIdent ((finFull ++ `run).eraseMacroScopes)
    let finCtors ← finStates.toArray.mapM (fun st => do
      let binders ← st.fields.toArray.mapM (fun (f, ty) => `(bracketedBinder| ($(mkIdent f) : $ty)))
      `(Lean.Parser.Command.ctor| | $(stLocalName st.idx):ident $binders*))
    let finIndCmd ← `($[$vis?:visibility]? inductive $finSn:ident where
      $[$finCtors]*)
    Lean.Elab.Command.elabCommand finIndCmd
    let finAlts ← finStates.toArray.mapM (fun st => do
      let pats := st.fields.toArray.map (fun (f, _) => (mkIdent f : Term))
      let cn := stLocalName st.idx
      let patTerm ← if pats.isEmpty then `(.$cn) else `(.$cn $pats*)
      `(matchAltExpr| | $patTerm => $(st.body)))
    let finStepCmd ← `($[$vis?:visibility]? partial def $finStepn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) : $finSn → IO Unit :=
      fun st => match st with
        $finAlts:matchAlt*)
    Lean.Elab.Command.elabCommand finStepCmd
    let finCapBinders ← finCaptures.toArray.mapM (fun (x, t) => `(bracketedBinder| ($(mkIdent x) : $t)))
    let finDoneTy ← `(Unit → IO Unit)
    let finFailTy ← `($raiseTy → IO Unit)
    let finCapArgs := finCaptures.toArray.map (fun (x, _) => (mkIdent x : Term))
    let finS0App ← `($(stIdent finFull 0) $finCapArgs* $(mkIdent doneName) $(mkIdent failName) $(mkIdent abortName))
    let finRunCmd ← `($[$vis?:visibility]? def $finRunn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $finCapBinders*
        ($(mkIdent doneName) : $finDoneTy)
        ($(mkIdent failName) : $finFailTy) ($(mkIdent abortName) : $abortTy) : IO Unit :=
      $finStepn $(mkIdent c.getId) $(mkIdent asyncLocalField) $finS0App)
    Lean.Elab.Command.elabCommand finRunCmd
  let ctors ← allStates.toArray.mapM (fun st => do
    let binders ← st.fields.toArray.mapM (fun (f, ty) => `(bracketedBinder| ($(mkIdent f) : $ty)))
    `(Lean.Parser.Command.ctor| | $(stLocalName st.idx):ident $binders*))
  let sn := mkIdent ((n.getId ++ `St).eraseMacroScopes)
  let stepn := mkIdent ((n.getId ++ `step).eraseMacroScopes)
  let runn := mkIdent ((n.getId ++ `run).eraseMacroScopes)
  let indCmd ← `($[$vis?:visibility]? inductive $sn:ident where
    $[$ctors]*)
  Lean.Elab.Command.elabCommand indCmd
  if rawSpecializeOn then
    let helperCmds ← allStates.toArray.mapM (fun st => do
      let binders ← st.fields.toArray.mapM (fun (f, ty) => `(bracketedBinder| ($(mkIdent f) : $ty)))
      let helper := stateStepIdent ctx.name st.idx
      `(private partial def $helper:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
          ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $binders* : IO Unit :=
        $(st.body)))
    let helpersCmd ← `(mutual
      $helperCmds:command*
      end)
    Lean.Elab.Command.elabCommand helpersCmd
  let matchAlts ← allStates.toArray.mapM (fun st => do
    let pats := st.fields.toArray.map (fun (f, _) => (mkIdent f : Term))
    let cn := stLocalName st.idx
    let patTerm ← if pats.isEmpty then `(.$cn) else `(.$cn $pats*)
    let body ← if rawSpecializeOn then
        let helper := stateStepIdent ctx.name st.idx
        let cId := mkIdent c.getId
        let localId := mkIdent asyncLocalField
        if pats.isEmpty then `($helper $cId $localId) else `($helper $cId $localId $pats*)
      else pure st.body
    `(matchAltExpr| | $patTerm => $body))
  let stepCmd ← `($[$vis?:visibility]? partial def $stepn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
      ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) : $sn → IO Unit :=
    fun st => match st with
      $matchAlts:matchAlt*)
  Lean.Elab.Command.elabCommand stepCmd
  let doneId := mkIdent doneName
  let abortId := mkIdent abortName
  let s0BaseArgs : List Term := authored.map (fun x => (mkIdent x : Term)) ++ [(doneId : Term)]
  let unscoped : Term ← `(LeanIn.Async.AbortDestination.unscoped)
  let authoredArgs := authored.toArray.map (fun x => (mkIdent x : Term))
  let runWithAbortn := mkIdent ((n.getId ++ `runWithAbort).eraseMacroScopes)
  -- Wrapper terms used only when a finalizer exists; names avoid every authored/body identifier.
  let wrapperTaken : List Name := taken ++ [doneName, abortName, failName]
  let wBodyDone := freshSyntheticName wrapperTaken "__asyncBodyDone"
  let wBodyAbort := freshSyntheticName wrapperTaken "__asyncBodyAbort"
  let wFinDone := freshSyntheticName wrapperTaken "__asyncFinDone"
  let wFinFail := freshSyntheticName wrapperTaken "__asyncFinFail"
  let wFinAbort := freshSyntheticName wrapperTaken "__asyncFinAbort"
  let bodyDoneId := mkIdent wBodyDone
  let bodyAbortId := mkIdent wBodyAbort
  let finDoneId := mkIdent wFinDone
  let finFailId := mkIdent wFinFail
  let finAbortId := mkIdent wFinAbort
  let emptyLocal : Term ← `(({} : LeanIn.Task.Local))
  let bodyStartArgs : Array Term :=
    authoredArgs ++ [(bodyDoneId : Term), (bodyAbortId : Term)]
  let bodyStartCall ← `($stepn $(mkIdent c.getId) $(mkIdent asyncLocalField) ($(stIdent n.getId 0) $bodyStartArgs*))
  let bodyLambda ← `(fun ($bodyDoneId : LeanIn.Async.CompletionOf $raiseTy $res)
      ($bodyAbortId : $abortTy) => $bodyStartCall)
  let finTarget := mkIdent ((declId ++ `finally ++ `run).eraseMacroScopes)
  let finCapArgsFor := finCaptures.toArray.map (fun (x, _) => (mkIdent x : Term))
  let finLambda ← `(fun ($finDoneId : Unit → IO Unit) ($finFailId : $raiseTy → IO Unit)
      ($finAbortId : $abortTy) =>
    $finTarget $(mkIdent c.getId) $(mkIdent asyncLocalField) $finCapArgsFor* $finDoneId $finFailId $finAbortId)
  if let some _ := finStates? then
    -- With a finalizer, `runWithAbort` wraps body/fail/abort through `finallyDirect`, forwarding its hidden
    -- local to the body step and the finalizer runner; public `run` seeds the empty local and the unscoped
    -- destination by calling it.
    let directBody ← `(LeanIn.Async.finallyDirect $bodyLambda $finLambda $doneId $abortId)
    let runWithAbortCmd ← `($[$vis?:visibility]? def $runWithAbortn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $params*
        ($doneId : $doneTy) ($abortId : $abortTy) : IO Unit :=
      $directBody)
    Lean.Elab.Command.elabCommand runWithAbortCmd
    let publicCall ← `($runWithAbortn $(mkIdent c.getId) $emptyLocal $authoredArgs* $doneId $unscoped)
    let runCmd ← `($[$vis?:visibility]? def $runn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) $params* ($doneId : $doneTy) : IO Unit :=
      $publicCall)
    Lean.Elab.Command.elabCommand runCmd
  else
    let publicS0Args : Array Term := (s0BaseArgs ++ [unscoped]).toArray
    let publicS0 ← `($(stIdent n.getId 0) $publicS0Args*)
    let runCmd ← `($[$vis?:visibility]? def $runn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) $params* ($doneId : $doneTy) : IO Unit :=
      $stepn $(mkIdent c.getId) $emptyLocal $publicS0)
    Lean.Elab.Command.elabCommand runCmd
    -- The generated internal runner carrying the caller's hidden local and abort destination; the public
    -- `run` above keeps its signature and seeds the empty local and the default unscoped destination.
    let withAbortS0Args : Array Term := (s0BaseArgs ++ [(abortId : Term)]).toArray
    let withAbortS0 ← `($(stIdent n.getId 0) $withAbortS0Args*)
    let runWithAbortCmd ← `($[$vis?:visibility]? def $runWithAbortn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $params*
        ($doneId : $doneTy) ($abortId : $abortTy) : IO Unit :=
      $stepn $(mkIdent c.getId) $(mkIdent asyncLocalField) $withAbortS0)
    Lean.Elab.Command.elabCommand runWithAbortCmd
  -- The generated internal spawn runners carrying the caller's abort destination: a compiled
  -- `spawn`/`spawnAwait` call targets these and passes the caller state's `__asyncAbort` as the final
  -- argument, so a child transport abort reaches the inherited destination directly. The public
  -- `spawn`/`spawnAwait` below keep their signatures and seed `AbortDestination.unscoped`.
  let others := authoredInfo
  let binders ← others.toArray.mapM (fun (x, t) => `(bracketedBinder| ($(mkIdent x) : $t)))
  let ids := others.toArray.map (fun (x, _) => (mkIdent x : Term))
  let pushId := mkIdent `push
  let cellName := mkIdent `cell
  let spawnWithAbortn := mkIdent ((n.getId ++ `spawnWithAbort).eraseMacroScopes)
  let spawnWithAbortBody ← `(do
    let $cellName ← LeanIn.Runtime.RawCell.new
    ($pushId (LeanIn.Task.Item.ofAction
      ($runWithAbortn $(mkIdent c.getId) $(mkIdent asyncLocalField) $ids*
        ({ done := fun v => LeanIn.Runtime.RawCell.resolve $cellName (.ok v),
           fail := fun e => LeanIn.Runtime.RawCell.resolve $cellName (.error e) } :
          LeanIn.Async.CompletionOf $raiseTy $res)
        $abortId)))
    pure $cellName)
  let spawnWithAbortCmd ← `($[$vis?:visibility]? def $spawnWithAbortn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
    ($pushId : LeanIn.Task.Item → BaseIO Unit)
    ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $binders*
    ($abortId : $abortTy) :
      IO (LeanIn.Runtime.RawCell (Except $raiseTy $res)) := $spawnWithAbortBody)
  Lean.Elab.Command.elabCommand spawnWithAbortCmd
  let spawnAwaitWithAbortn := mkIdent ((n.getId ++ `spawnAwaitWithAbort).eraseMacroScopes)
  let spawnAwaitWithAbortBody ← `(do
    ($pushId (LeanIn.Task.Item.ofAction
      ($runWithAbortn $(mkIdent c.getId) $(mkIdent asyncLocalField) $ids* $doneId $abortId))))
  let spawnAwaitWithAbortCmd ← `($[$vis?:visibility]? def $spawnAwaitWithAbortn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
    ($pushId : LeanIn.Task.Item → BaseIO Unit)
    ($(mkIdent c.getId) : $cty) ($(mkIdent asyncLocalField) : LeanIn.Task.Local) $binders*
    ($doneId : $doneTy) ($abortId : $abortTy) : IO Unit := $spawnAwaitWithAbortBody)
  Lean.Elab.Command.elabCommand spawnAwaitWithAbortCmd
  -- The authored entry declaration: ordinary parameters, a result, and compiler-owned completion.
  if let some _ := finStates? then
    let entryTaken : List Name :=
      wrapperTaken ++ [wBodyDone, wBodyAbort, wFinDone, wFinFail, wFinAbort]
    let wEntryK := freshSyntheticName entryTaken "k"
    let wEntryCtx := freshSyntheticName (entryTaken ++ [wEntryK]) "ctx"
    let kId := mkIdent wEntryK
    let ctxId := mkIdent wEntryCtx
    let ctxLocal : Term ← `(($ctxId).«local»)
    let entryBodyStart ← `($stepn $(mkIdent c.getId) $ctxLocal ($(stIdent n.getId 0) $bodyStartArgs*))
    let entryBodyLambda ← `(fun ($bodyDoneId : LeanIn.Async.CompletionOf $raiseTy $res)
        ($bodyAbortId : $abortTy) => $entryBodyStart)
    let entryFinLambda ← `(fun ($finDoneId : Unit → IO Unit) ($finFailId : $raiseTy → IO Unit)
        ($finAbortId : $abortTy) =>
      $finTarget $(mkIdent c.getId) $ctxLocal $finCapArgsFor* $finDoneId $finFailId $finAbortId)
    let entryCall ← if pinnedBody then
      `(LeanIn.Async.finallyEntryPinned $(mkIdent c.getId) $entryBodyLambda $entryFinLambda $kId $unscoped $ctxId)
    else
      `(LeanIn.Async.finallyEntry $entryBodyLambda $entryFinLambda $kId $unscoped $ctxId)
    let publicCmd ← `($[$vis?:visibility]? def $n:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) $params* : LeanIn.Task.EAsync $raiseTy $res :=
      ⟨fun $kId $ctxId => $entryCall⟩)
    Lean.Elab.Command.elabCommand publicCmd
  else
    let publicCmd ← `($[$vis?:visibility]? def $n:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
        ($(mkIdent c.getId) : $cty) $params* : LeanIn.Task.EAsync $raiseTy $res :=
      ⟨fun k ctx => $runWithAbortn $(mkIdent c.getId) ((ctx).«local») $authoredArgs*
        ({ done := fun v => k (.ok v) ctx, fail := fun e => k (.error e) ctx } :
          LeanIn.Async.CompletionOf $raiseTy $res) $unscoped⟩)
    Lean.Elab.Command.elabCommand publicCmd
  if let some d := doc? then
    let declared := declaredName (← Lean.getEnv) (ctx.ns ++ n.getId)
    Lean.Elab.Command.liftTermElabM <| Lean.addDocString declared Syntax.missing d
  -- The spawner: the completion cell holds the machine's `Except`, and both channels resolve it. A direct
  -- caller keeps the public signature and seeds `AbortDestination.unscoped` through the with-abort runner.
  let spawnn := mkIdent ((n.getId ++ `spawn).eraseMacroScopes)
  let body ← `($spawnWithAbortn $pushId $(mkIdent c.getId) $emptyLocal $ids* LeanIn.Async.AbortDestination.unscoped)
  let spawnCmd ← `($[$vis?:visibility]? def $spawnn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
    ($pushId : LeanIn.Task.Item → BaseIO Unit)
    ($(mkIdent c.getId) : $cty) $binders* :
      IO (LeanIn.Runtime.RawCell (Except $raiseTy $res)) := $body)
  Lean.Elab.Command.elabCommand spawnCmd
  -- The spawn-awaiter: the child starts through the executor's inject and its terminal step calls the
  -- caller's own completion inline on its completing thread — no cell in the resume path. A direct caller
  -- keeps the public signature and seeds the empty local and `AbortDestination.unscoped` through the
  -- with-abort runner.
  let spawnAwaitn := mkIdent ((n.getId ++ `spawnAwait).eraseMacroScopes)
  let spawnAwaitBody ← `($spawnAwaitWithAbortn $pushId $(mkIdent c.getId) $emptyLocal $ids* $doneId LeanIn.Async.AbortDestination.unscoped)
  let spawnAwaitCmd ← `($[$vis?:visibility]? def $spawnAwaitn:ident [LeanIn.Runtime.IntoRaise $raiseTy] [LeanIn.Runtime.OutOfRaise $raiseTy]
    ($pushId : LeanIn.Task.Item → BaseIO Unit)
    ($(mkIdent c.getId) : $cty) $binders* ($doneId : $doneTy) : IO Unit := $spawnAwaitBody)
  Lean.Elab.Command.elabCommand spawnAwaitCmd
  modifyEnv fun env =>
    LeanIn.Async.spawnAttr.ext.addEntry env (declaredName env (ctx.ns ++ (n.getId ++ `spawn)))
  modifyEnv fun env =>
    LeanIn.Async.spawnAttr.ext.addEntry env (declaredName env (ctx.ns ++ (n.getId ++ `spawnAwait)))
  modifyEnv fun env =>
    LeanIn.Async.machineAttr.ext.addEntry env (declaredName env (ctx.ns ++ (n.getId ++ `run)))

end LeanIn.Async

namespace LeanIn.Async.Op

def leanIn (c : LeanIn.Runtime.Conn) (clock : LeanIn.Runtime.Clock) : Interface where
  readFn := fun d n resume =>
    if clock.swept then
      LeanIn.Runtime.Io.recvStallRaw c d n resume
    else
      LeanIn.Runtime.Io.recvTimeoutRaw c clock.schedule d n resume
  sendFn := fun bytes resume => LeanIn.Runtime.Io.sendRaw c bytes resume
  sendAllFn := fun chunks resume => LeanIn.Runtime.Io.sendAllRaw c chunks resume
  closeFn := fun resume => LeanIn.Runtime.Io.closeRaw c >>= fun accepted => resume accepted

end LeanIn.Async.Op

end
