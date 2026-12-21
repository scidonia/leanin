module

public import LeanIn.Task.Slot
public import LeanIn.Task.Basic
public import LeanIn.Sched.Executor
public import Std.Sync.Mutex

public section
/-!
# Reusable owner-lane await slots

`AwaitSlot α` holds the single-flight state of one owner-lane await that can be reused sequentially. A
start claims the slot as idle, registers one preallocated reusable closed-settlement `Task.Item` through
the caller's `OwnerStop` capability, and runs the operation under a fresh `Task.Cancel` token. The
completion commits the caller's continuation as an owner-lane item through that same stop registration;
an accepted commit clears the slot to idle for the next sequential start, while a refused commit retires
the slot and leaves the registered abort callback for the stop's queued closed item. A start on an
active slot returns `.error .busy`, one on a retired slot returns `.error .closed`, and a context with
no `OwnerStop` capability returns `.error .noOwnerCapability` before any state or registration changes.
The same closed item is registered again on each sequential start, so the closed settlement and the
completion registration are reused rather than allocated per await.

**Fresh token and context per await.** Each active await gets a fresh `Task.Cancel` and a rebuilt
immutable `Task.Ctx` preserving the caller's routes, `ownerStop`, `ownerState`, `executorToken`, worker
identity, `ownerWake`, `resumeSharedAdmission` and ambient `local`. Reusing a `Task.Cancel` token across
awaits is rejected because token settlement, cleanup accounting and cancellation watches are monotone
per computation; mutating or sharing the caller's `Task.Ctx` is rejected because the context carries the
routes and firing identity every step reads. The caller's token is stamped on the committed continuation
item so cancelling the caller skips the continuation, while the fresh token belongs to the operation's
own steps.

**Closed settlement and limits.** The preallocated closed item takes the pending abort callback from the
slot state (`active → retired none` or `retired (some abort) → retired none`) outside the lock and invokes
it with `AwaitSlot.closedError`; a refused completion commit transitions `active` to
`retired (some abort)` so the stop's queued item runs the abort exactly once. Each start claims a fresh
generation, and the completion, refused-registration and synchronous-throw cleanup paths change the state
only while that generation is still active, so a late cleanup from an earlier await cannot clear or retire
a later active await. A synchronous throw from
`op.step` retires the registration, returns the slot to idle and rethrows. A raw asynchronous throw from
a suspended operation has no settlement channel here: it leaves the slot active and its abort callback
pending until the owner stops, which then runs the closed settlement. `start` returns `.ok ()` once
`op.step` has returned; a synchronous completion may already have committed and queued the continuation
before that return.

`AwaitSlot` does not wire `PinnedConn` or `Net` here. Integrating it per connection would still pay the
`OwnerStop` stop-hook list append and a fresh context and token per await, and a concurrency fallback
would complicate exactly-once settlement; the standalone slot is usable by a caller that serialises its
own awaits.
-/

namespace LeanIn.Runtime

/-- **Why `AwaitSlot.start` refused to start or continue an await.** -/
inductive AwaitSlotRefusal where
  /-- Another await is active on this slot. -/
  | busy
  /-- The caller's context has no `OwnerStop` capability for owner-lane settlement. -/
  | noOwnerCapability
  /-- The slot's owner has stopped, or the slot is already retired after stop or a refused registration. -/
  | closed
  deriving Inhabited, BEq, Repr

/-- The private single-flight state of an await slot: idle with the next generation number, one active
await carrying its generation and abort callback, or a retired slot that may still hold a pending abort
for the stop's queued closed item. -/
private inductive AwaitSlotState where
  | idle (nextGen : Nat)
  | active (gen : Nat) (abort : IO.Error → IO Unit)
  | retired (abort : Option (IO.Error → IO Unit))

/-- The private representation of an await slot: its state lock and the one reusable closed item. -/
private structure AwaitSlotImpl where
  state : Std.Mutex AwaitSlotState
  closedItem : LeanIn.Task.Item

/-- The operations behind an await slot, kept in a private spec so the public type has no public
eliminator: no `cases` can reach the state mutex or the closed item. -/
private structure AwaitSlotSpec (α : Type) where
  ty : Type
  ofImpl : AwaitSlotImpl → ty
  toImpl : ty → AwaitSlotImpl

private def awaitSlotSpecImpl (α : Type) : AwaitSlotSpec α where
  ty := AwaitSlotImpl
  ofImpl := id
  toImpl := id

private opaque awaitSlotSpec (α : Type) : AwaitSlotSpec α := awaitSlotSpecImpl α

/-- **A reusable single-flight owner-lane await slot.** A value of this type is opaque: a caller can hand
it to `start` but cannot construct one, read its fields or pattern-match it. -/
def AwaitSlot (α : Type) : Type := (awaitSlotSpec α).ty

private def AwaitSlot.ofImpl {α : Type} (s : AwaitSlotImpl) : AwaitSlot α :=
  (awaitSlotSpec α).ofImpl s
private def AwaitSlot.toImpl {α : Type} (s : AwaitSlot α) : AwaitSlotImpl :=
  (awaitSlotSpec α).toImpl s

namespace AwaitSlot

/-- **The stable error delivered to an active await when its owner stops before it settles.** -/
def closedError : IO.Error :=
  .userError "AwaitSlot: the owner stopped before the await settled"

/-- **Allocate an empty await slot.** The slot starts idle and preallocates the one reusable closed
settlement item whose action takes a pending abort callback from the slot state and invokes it with
`AwaitSlot.closedError` outside the lock.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def new {α : Type} : IO (AwaitSlot α) := do
  let state ← Std.Mutex.new (AwaitSlotState.idle 0 : AwaitSlotState)
  let closedItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction do
    let abort? ← state.atomically do
      match ← get with
      | .active _ abort =>
          set (AwaitSlotState.retired none)
          return some abort
      | .retired (some abort) =>
          set (AwaitSlotState.retired none)
          return some abort
      | .retired none => return none
      | .idle _ => return none
    match abort? with
    | some abort => abort closedError
    | none => pure ()
  return AwaitSlot.ofImpl (⟨state, closedItem⟩ : AwaitSlotImpl)

/-- **Start one single-flight owner-lane await on the slot.**

The caller's context must carry an `OwnerStop` capability; without one the call returns
`.error .noOwnerCapability` and changes neither slot state nor registration. Under the slot lock an
active slot refuses with `.error .busy`, a retired slot refuses with `.error .closed`, and an idle slot
becomes active with `abort` recorded. The reusable closed item is registered through that capability;
if registration answers `none` the slot becomes retired with no pending abort and this returns
`.error .closed` without calling `abort` because nothing was started. The idle claim records the next
generation as the claimed generation; the refusal, completion and synchronous-throw paths update the slot
only while that claimed generation is still active, so they cannot clear or retire a later await after an
earlier await completed and yielded the slot.

The operation runs under a fresh `Task.Cancel` token and a rebuilt context preserving the caller's
routes, owner capability, firing identity, executor token, worker metadata, owner wake and ambient
local. The operation's continuation commits the caller's `k v` as an owner-lane item
`Task.Item.ofIndexed (some ctx.cancel) (fun _ => k v)` through `Sched.Executor.OwnerStop.commitOwner`
on the same registration; the caller's token on the item makes cancellation skip the continuation, and
`commitOwner` selects owner-made or foreign delivery itself. An accepted commit returns the slot to idle
for sequential reuse; a refused commit leaves the slot retired with the abort pending for the stop's
queued closed item. A synchronous throw from `op.step` retires the registration, returns the slot to
idle and rethrows. `start` returns `.ok ()` once `op.step` has returned, whether the operation completed
synchronously or suspended; a raw asynchronous throw after suspension leaves the slot active until the
owner stops.
**Awaitability:** task-op — task-layer IO/BaseIO operation; not machine-awaitable. -/
def start {α : Type} (slot : AwaitSlot α) (ctx : LeanIn.Task.Ctx) (op : LeanIn.Task.Async α)
    (k : α → IO Unit) (abort : IO.Error → IO Unit) :
    IO (Except AwaitSlotRefusal Unit) := do
  let some cap := ctx.ownerStop
    | return .error .noOwnerCapability
  let impl := AwaitSlot.toImpl slot
  let claim : Except AwaitSlotRefusal Nat ← impl.state.atomically do
    match ← get with
    | .idle nextGen =>
        set (AwaitSlotState.active nextGen abort)
        return Except.ok nextGen
    | .active _ _ => return Except.error AwaitSlotRefusal.busy
    | .retired _ => return Except.error AwaitSlotRefusal.closed
  let claimedGen ← match claim with
    | Except.error refusal => return .error refusal
    | Except.ok gen => pure gen
  match ← LeanIn.Sched.Executor.OwnerStop.register cap impl.closedItem with
  | none =>
      impl.state.atomically do
        match ← get with
        | .active g _ =>
            if g == claimedGen then
              set (AwaitSlotState.retired none)
            else
              pure ()
        | _ => pure ()
      return .error .closed
  | some stopId =>
      try
        let cancel ← LeanIn.Task.Cancel.new
        let opCtx := { ctx with cancel := cancel }
        let finish (v : α) : IO Unit := do
          let completion : LeanIn.Task.Item :=
            LeanIn.Task.Item.ofIndexed (some ctx.cancel) (fun _ => k v)
          let admission ← LeanIn.Sched.Executor.OwnerStop.commitOwner cap stopId completion
          match admission with
          | .accepted =>
              impl.state.atomically do
                match ← get with
                | .active g _ =>
                    if g == claimedGen then
                      set (AwaitSlotState.idle (claimedGen + 1))
                    else
                      pure ()
                | _ => pure ()
          | .refused =>
              impl.state.atomically do
                match ← get with
                | .active g abort =>
                    if g == claimedGen then
                      set (AwaitSlotState.retired (some abort))
                    else
                      pure ()
                | _ => pure ()
        op.step (fun v _ => finish v) opCtx
        return .ok ()
      catch e =>
        LeanIn.Sched.Executor.OwnerStop.cancel cap stopId
        impl.state.atomically do
          match ← get with
          | .active g _ =>
              if g == claimedGen then
                set (AwaitSlotState.idle (claimedGen + 1))
              else
                pure ()
          | _ => pure ()
        throw e

end AwaitSlot

end LeanIn.Runtime
