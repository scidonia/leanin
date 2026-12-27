module

public import Std
public import LeanIn.Async.Op


public section
/-!
# The runtime-neutral representation of a compiled machine

A compiled `async` machine's generated states are resumed through two things: the effect interface it
suspends on, and the completion it ends through. This module states both in terms a backend can use without
naming the LeanIn runtime, so a second backend — `LeanIn.Async.StdAsync` — drives the same generated
`run` while remembering nothing of `LeanIn.Runtime`, `LeanIn.Task` or the scheduler.

The completion's failure channel is parameterized by the machine family's raise type `ε`: a machine
declaring `raises E` ends through `CompletionOf E α`, while the `Completion α` abbrev keeps the
`IO.Error`-raised shape every existing caller uses. A machine also carries an internal abort destination
beside its completion: a transport abort's reason is always an `IO.Error` at every raise type `ε`, and it
is delivered to an `AbortDestination` distinct from `CompletionOf.fail`, so it never maps into `ε` or
enters the typed fail channel. Under compiled lowering the native abort source is a transport failure
from `LeanIn.Async.Op.read`/`Op.send`/`Op.sendAll`, which invokes the destination directly and bypasses
typed catch handlers; compiled `spawn`/`spawnAwait` calls inherit the caller's destination. The observer
surface is the `CompletionOf` and `AbortDestination` pair passed to the generated `runWithAbort`.

A compiled body can also await a pending computation. `Machine.awaitOp` is that awaiting form stated
neutrally: the route and the pending computation are the backend's, selected by an `Awaitable` instance, so
the same body can be driven by the LeanIn executor or by `Std.Async`. The LeanIn instance is the guarded
`Task.Async` runner in `LeanIn.Async`; `LeanIn.Async.StdAsync` supplies the stock-runtime instance.
`Machine.awaitOp` stays the direct/context-less compatibility path (existing custom `Awaitable` instances
compile unchanged). Compiled lowering wraps the authored route and the machine's hidden `__asyncLocal` into a
route value — `Machine.ContextRoute.mk __asyncLocal push` — and calls the existing `Machine.awaitOp`, so an
awaited operation observes the entry `Local`, while a direct caller or a context-less entry keeps the
default-empty behavior. `ContextRoute` is a plain route structure, not a new classifier-recognized top-level
name, effect verb or awaitability row: the compiler still recognizes the existing `awaitOp` spellings and
emits `Machine.awaitOp` from them.

The LeanIn adapter stays where it was: `LeanIn.Async.Op.leanIn` builds the interface over a
`LeanIn.Runtime.Conn`, and `LeanIn.Async.awaitOp` starts a LeanIn `Task.Async` from the executor's inject. The
LeanIn `Awaitable` instance routes a raw `IO.Error` thrown by the awaited computation's synchronous step, by an
item under the await context token, or by any item pushed through the awaited context routes (`resume`,
`routeAt`, `resumeShared`) into the machine's failure channel once. A raw throw raised inline inside a callback
invoked by an item whose route or token belongs to another context and which was not pushed through those
awaited context routes remains outside; so do the direct public `LeanIn.Async.awaitOp` and hand-written
`Task.Async.spawn`/`Async.finallyWith` raw throws (the direct-caller limits).
-/

namespace LeanIn.Async

/-- The two terminal channels of a compiled machine: a successful result and a raise of the machine's
raise type `ε`. The callback syntax exposes this continuation directly: a compiled callback machine takes
the done and fail continuations as direct `R → IO Unit` / `ε → IO Unit` parameters and constructs no
`CompletionOf` value, while a result-bearing `async def` hides the record behind the entry its backend
generates. `CompletionOf`'s public two-field shape is unchanged. An abort is not one of these channels: it
travels through the internal `AbortDestination` below. -/
structure CompletionOf (ε : Type) (α : Type) where
  /-- Deliver the machine's result. -/
  done : α → IO Unit
  /-- Deliver the machine's ordinary failure, in the machine family's raise type. -/
  fail : ε → IO Unit

/-- The `IO.Error`-raised completion, the compat surface for existing callers. -/
abbrev Completion (α : Type) := CompletionOf IO.Error α

/-- The internal destination of a transport abort's reason, distinct from `CompletionOf.fail`: always
`IO.Error` at every machine raise type `ε`, never mapped into `ε` and never entering the typed fail
channel. A compiled machine's state carries one so the destination survives suspension to cleanup; an
observer installs its abort callback as this destination alongside the `CompletionOf` callbacks passed
to the generated `runWithAbort`. -/
abbrev AbortDestination := IO.Error → IO Unit

/-- The default abort destination: rethrow the abort reason at the resume site, unscoped. -/
def AbortDestination.unscoped : AbortDestination := fun reason => throw reason

/-- A compiled machine's neutral entry: the connection is the effect interface and the machine ends through
`CompletionOf ε`. A generated `run` with its own parameters applied has this shape when the declaration's
connection parameter is `LeanIn.Async.Op.Interface`. -/
abbrev MachineEntryOf (ε : Type) (α : Type) := Op.Interface → CompletionOf ε α → IO Unit

/-- The `IO.Error`-raised machine entry, the compat surface for existing callers. -/
abbrev MachineEntry (α : Type) := MachineEntryOf IO.Error α

namespace Machine

/-- **A backend's awaiting capability.** `ρ` is the route a backend needs to start a pending computation, `op`
is that computation, and `α` is the result the machine's continuation receives. The instance for a route and
computation chooses the backend, so the compiled body names neither the LeanIn executor nor `Std.Async`. -/
class Awaitable (ρ : Type) (op : Type) (α : outParam Type) where
  /-- Start `op` under the route, deliver its result to `resume`, and deliver a failure that has no result value
  to `fail` — the machine's failure channel. A backend whose computation carries its failure in the value
  (`Task.EAsync`, `Std.Async.Async`) resumes with that value; `fail` receives a raw `IO.Error` thrown by the
  computation's step or by a resumed item (`Std.Async` forwards a throw from its continuation there too). The
  LeanIn instance guards the awaited item: a synchronous `op.step` throw, a throw from an item scheduled under
  the await context token, and a throw from any item pushed through the awaited context routes (`resume`,
  `routeAt`, `resumeShared`) all set that token and reach `fail` once, while normal completion, typed failure
  values, transport aborts and cancellation resume unchanged. A raw throw raised inline inside a callback invoked
  by an item whose route or token belongs to another context and was not pushed through those awaited context
  routes remains outside the guard, as does a raw throw from the direct public `LeanIn.Async.awaitOp` or a
  hand-written `Task.Async.spawn`/`Async.finallyWith` body. The LeanIn instance executes a non-pinned
  compiled machine's awaited computation under an ownerless operation context, so the task-op worker and
  owner-lane observations answer `none` there; a `PinnedConn`-carried pinned body lowers through the bound
  connection route and observes that owner lane. -/
  await : ρ → op → (α → IO Unit) → (IO.Error → IO Unit) → IO Unit

/-- A route paired with the ambient `Local` a compiled machine threads into its awaited operation. Compiled
lowering wraps the authored route into `Machine.ContextRoute.mk __asyncLocal push` and calls the existing
`Machine.awaitOp`; a backend supplies an `Awaitable` instance for the route value, while existing custom routes
remain compatible through the low-priority fallback instance below (which delegates to the underlying `push`).
This is a plain route structure, not a new classifier-recognized top-level name, effect verb or awaitability
row. -/
structure ContextRoute (L : Type) (ρ : Type) where
  /-- The local value carried from the compiled machine's hidden `__asyncLocal` runner parameter. -/
  «local» : L
  /-- The underlying backend route (the executor's inject for LeanIn). -/
  push : ρ

/-- The compatibility fallback: an existing `Awaitable` route serves a `ContextRoute` by delegating to its
underlying `push` and ignoring the local value. It has low priority so a backend's specialized instance for
the route value wins. -/
instance (priority := low) {L ρ op α : Type} [Awaitable ρ op α] :
    Awaitable (ContextRoute L ρ) op α where
  await := fun route op resume fail => Awaitable.await route.push op resume fail

/-- **The backend-neutral awaiting form.** A compiled body writes
`await (LeanIn.Async.Machine.awaitOp push op)`; the generator appends the machine's continuation and its
failure channel, and the `Awaitable` instance for the route and computation starts it. The continuation
receives the computation's own result type unchanged — an `EAsync`'s `Except` stays in the value, and
`Std.Async.Async`'s failure, which is its value's `Except`, does too. The failure channel receives a raw
`IO.Error` thrown by the awaited computation's step, by an item under the await context token, or by an item
pushed through the awaited context routes; the LeanIn instance sets the await context token and delivers `fail`
once for such a throw, leaving raw throws from items outside those routes, the direct public await form, the
pinned route helper and hand-written `Task.Async.spawn`/`Async.finallyWith` bodies outside its guard.
Under the LeanIn instance a non-pinned compiled machine's awaited computation runs under an ownerless
operation context, so the task-op worker and owner-lane observations (`Task.Async.currentOwnerLane?`,
`Task.Async.worker?`) answer `none` there; a `PinnedConn`-carried pinned body lowers through
`(PinnedConn.route c).awaitOp` with the bound connection owner-lane context and observes that lane.
This is the direct/context-less compatibility path for custom and existing `Awaitable` instances and direct
callers; compiled lowering of both source spellings wraps the route and hidden local into
`Machine.ContextRoute.mk __asyncLocal push` and calls this same `Machine.awaitOp`. It does not add a new
classifier-recognized top-level name, effect verb or awaitability row.
**Awaitability:** machine-direct — recognized by the async classifier; await directly in async def; monadic code bridges to the plain verb. -/
def awaitOp {ρ op α : Type} [Awaitable ρ op α] (push : ρ) (op : op) (resume : α → IO Unit)
    (fail : IO.Error → IO Unit) : IO Unit :=
  Awaitable.await push op resume fail

end Machine

end LeanIn.Async
