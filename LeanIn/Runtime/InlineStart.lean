module

public import Std
public import LeanIn.Task.Basic
public import LeanIn.Sched.Executor
public import Std.Sync.Mutex

public section
/-!
# Inline first-step start

`Runtime.startInline` and `Runtime.startInlineWithCancel` run the first step of a
`LeanIn.Task.Async` synchronously on the calling thread and report whether it finished there or
suspended.

**Implemented.** Both verbs build the child context as `{ ctx with cancel := cancel }`, preserving
every other field (`resume`, `routeAt`, `resumeShared`, `resumeSharedAdmission`, `ownerStop`,
`ownerState`, `ownerWake`, `executorToken`, `worker`, `workerKnown` and `«local»`), and call
`a.step` on the calling thread. Synchronous completion — the completion continuation called before
`a.step` returns — returns `.completed v` with no `Task.Join`, no `Task.Item`, no inject or queue
push and no `Task.Task` handle. `startInlineWithCancel` performs no token allocation on that path;
its only allocation is the internal state cell (`startInline` also mints one fresh child
`Task.Cancel` because a deferred handle needs a token). A suspending step allocates a
`Task.Join α` cell under the state lock, pairs it with the supplied token as a standard
`Task.Task α`, stores and returns that handle as `.deferred handle`, and settles it through
`Task.settleCompleted handle ctx'.resume v` when the completion continuation runs later. The
handle's await, cancel and finalizer behavior is the ordinary task layer's; the deferred path does
not avoid the `Join`, handle or token allocations, and it makes no allocation claim for whatever
the step itself allocated before suspending. The existing `Task.Async.spawn`,
`Runtime.Spawn.spawn` and `Task.Async.spawnShared` are unchanged and still enqueue their first
step, and no placement guarantee changes.

**Contract.** A synchronous completion calls its continuation before `a.step` returns. A
suspending step's continuation must not be called concurrently before `startInline` or
`startInlineWithCancel` returns; executor-driven operations satisfy this, and a custom
`Task.Async` that resumes its continuation before its `step` returns (from another thread) is
unsupported. Internally the state lock still accepts a completion that arrives while `step` is
running, but the ordering above is the supported contract. A defensive duplicate completion
callback after the first does nothing. If `a.step` throws during the synchronous call, the
exception propagates to the caller; there is no handle to clean up and the unpublished state cell
is abandoned, so a synchronous throw is the caller's exception. On the deferred path, raw throws
from a resumed step follow the ordinary carrier/task layer behavior; this primitive adds no
settlement channel. Cancellation before the returned handle exists is not exposed through these
verbs.

**Caller-supplied token ownership (`startInlineWithCancel`).** On a synchronous completion the
supplied token is left untouched, so a caller may reuse a scope token across sequential
synchronous handlers. On a deferred completion the returned handle pairs the supplied token with
its join cell and settles that token (completed or cancelled) like any other `Task.Task`; after
that settlement do not share the token with another live handle, and do not reuse it for another
handler unless the handle is first settled by completion or cancellation as the scope token's
owner intends. The caller owns the token's lifetime, cancellation and cleanup. `startInline`
mints a fresh child `Task.Cancel` for each call, so callers need not manage a token; the fresh
token is dropped with no handle on the synchronous path.

**Limits.** Both verbs allocate one internal state cell even on the synchronous path, and
`startInline` always allocates one fresh `Task.Cancel`. The deferred path still allocates the
`Join` cell and the standard task handle with its supplied token. There is no cancellation
before the handle is returned, no replacement for `spawnShared` placement, and no allocation
claim for the suspended path beyond the primitive's own state, `Join` and handle.
-/

namespace LeanIn.Runtime

/-- The outcome of starting a computation's first step inline: either the step completed
synchronously on the calling thread with its value, or it suspended and returned the standard
task handle that will be settled by the computation's continuation. -/
inductive InlineStart (α : Type) where
  | completed (value : α)
  | deferred (handle : LeanIn.Task.Task α)

/-- The private state cell shared by the start call and the step's completion continuation. -/
private inductive InlineStartState (α : Type) where
  | running
  | completed (value : α)
  | deferred (handle : LeanIn.Task.Task α)

/-- **Run the first step of `a` synchronously on the calling thread using a caller-supplied
token.**

The child context is `{ ctx with cancel := cancel }`, preserving every other field. A synchronous
completion returns `.completed v` with no `Task.Join`, `Task.Item`, inject/queue push or
`Task.Task` handle and with the supplied token untouched; the primitive allocates only its
internal state cell. A suspending step allocates a `Join` cell, pairs it with `cancel` as a
standard `Task.Task α`, settles it through `Task.settleCompleted` on completion, and returns
`.deferred handle`. The completion continuation is not supported to run concurrently before this
call returns (executor-driven operations satisfy this; custom `Task.Async` implementations that
violate it are unsupported). A synchronous throw from `a.step` propagates to the caller and leaves
no handle. On the deferred path, await/cancel/finalizer semantics are the ordinary task layer's,
and raw throws from resumed steps follow the ordinary carrier/task layer behavior.

Token ownership: on a synchronous completion the supplied token is left untouched and may be
reused for sequential synchronous handlers. On a deferred completion the returned handle pairs
and settles the supplied token, so after that settlement do not share it with another live
handle; the caller owns the token's lifetime, cancellation and cleanup. Cancellation before the
returned handle exists is not exposed through this verb.

**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
public def startInlineWithCancel {α : Type} (ctx : LeanIn.Task.Ctx) (cancel : LeanIn.Task.Cancel)
    (a : LeanIn.Task.Async α) : IO (InlineStart α) := do
  let state ← Std.Mutex.new (InlineStartState.running : InlineStartState α)
  let childCtx : LeanIn.Task.Ctx := { ctx with cancel := cancel }
  a.step (fun v ctx' => do
    let captured ← state.atomically do
      match ← get with
      | .running =>
          set (InlineStartState.completed v)
          return none
      | .deferred handle =>
          set (InlineStartState.completed v)
          return some handle
      | .completed _ =>
          return none
    match captured with
    | some handle => LeanIn.Task.settleCompleted handle ctx'.resume v
    | none => pure ()) childCtx
  state.atomically do
    match ← get with
    | .completed v => return .completed v
    | .running =>
        let cell ← liftM (LeanIn.Task.Join.new : IO (LeanIn.Task.Join α))
        let handle : LeanIn.Task.Task α := ⟨cell, cancel⟩
        set (InlineStartState.deferred handle)
        return .deferred handle
    | .deferred handle => return .deferred handle

/-- **Run the first step of `a` synchronously on the calling thread with a fresh child token.**

Mints one fresh `Task.Cancel`, builds the child context as `{ ctx with cancel := childCancel }`
preserving every other field, and delegates to `startInlineWithCancel`. A synchronous completion
returns `.completed v` with no `Task.Join`, `Task.Item`, inject/queue push or `Task.Task` handle;
the fresh token is dropped and the primitive allocates only its internal state cell besides that
token. A suspending step returns `.deferred handle`, a standard `Task.Task α` paired with the
fresh token, with the ordinary task layer's await, cancel and finalizer behavior. The completion
continuation contract, synchronous-throw propagation and limits are those of
`startInlineWithCancel`.

**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
public def startInline {α : Type} (ctx : LeanIn.Task.Ctx) (a : LeanIn.Task.Async α) :
    IO (InlineStart α) := do
  let cancel ← LeanIn.Task.Cancel.new
  startInlineWithCancel ctx cancel a

end LeanIn.Runtime
