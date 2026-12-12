module
import Std.Sync.Basic
public import Std.Sync.Mutex
public section

namespace LeanIn.Sched

private structure OwnerCellImpl (α : Type) where
  mutex : Std.BaseMutex
  state : IO.Ref α

/-- The private operations behind `OwnerCell`. Keeping the representation in this private spec prevents a
public constructor or recursor from exposing the mutex or reference. -/
private structure OwnerCellSpec (α : Type) where
  ty : Type
  ofImpl : OwnerCellImpl α → ty
  toImpl : ty → OwnerCellImpl α

private def ownerCellSpecImpl (α : Type) : OwnerCellSpec α where
  ty := OwnerCellImpl α
  ofImpl := id
  toImpl := id

private opaque ownerCellSpec (α : Type) : OwnerCellSpec α := ownerCellSpecImpl α

/-- A worker's pool state and its exclusion lock. Its representation is abstract: owner fast-path operations
and wrapped shared accesses use the same underlying mutex and reference. -/
def OwnerCell (α : Type) : Type := (ownerCellSpec α).ty

private def OwnerCell.ofImpl {α : Type} (impl : OwnerCellImpl α) : OwnerCell α :=
  (ownerCellSpec α).ofImpl impl

private def OwnerCell.toImpl {α : Type} (cell : OwnerCell α) : OwnerCellImpl α :=
  (ownerCellSpec α).toImpl cell

private def OwnerCell.withLock {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] [MonadFinally m]
    (cell : OwnerCell α) (action : OwnerCellImpl α → m β) : m β := do
  let impl := OwnerCell.toImpl cell
  try
    (MonadLiftT.monadLift (m := BaseIO) (n := m) impl.mutex.lock : m Unit)
    action impl
  finally
    (MonadLiftT.monadLift (m := BaseIO) (n := m) impl.mutex.unlock : m Unit)

namespace OwnerCell

/-- Create one locked cell with the given state. -/
def new (value : α) : IO (OwnerCell α) := do
  let mutex ← Std.BaseMutex.new
  let state ← IO.mkRef value
  return OwnerCell.ofImpl ⟨mutex, state⟩

/-- Apply a state-value transition under the cell's lock and store its replacement. -/
def atomically {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] [MonadFinally m]
    (cell : OwnerCell α) (transition : α → m (β × α)) : m β :=
  OwnerCell.withLock (m := m) cell fun impl => do
    let state ← (MonadLiftT.monadLift (m := BaseIO) (n := m) impl.state.get : m α)
    let (result, nextState) ← transition state
    (MonadLiftT.monadLift (m := BaseIO) (n := m) (impl.state.set nextState) : m Unit)
    pure result

/-- Apply a state-value transition, store its replacement, then run a result action under the same lock. -/
def atomicallyThen {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] [MonadFinally m]
    (cell : OwnerCell α) (transition : α → m (β × α)) (afterSet : β → m γ) : m γ :=
  OwnerCell.withLock (m := m) cell fun impl => do
    let state ← (MonadLiftT.monadLift (m := BaseIO) (n := m) impl.state.get : m α)
    let (result, nextState) ← transition state
    (MonadLiftT.monadLift (m := BaseIO) (n := m) (impl.state.set nextState) : m Unit)
    afterSet result

/-- Inspect the state value under lock without exposing or changing its reference. -/
def inspect {m : Type → Type} [Monad m] [MonadLiftT BaseIO m] [MonadFinally m]
    (cell : OwnerCell α) (action : α → m β) : m β :=
  OwnerCell.withLock (m := m) cell fun impl => do
    let state ← (MonadLiftT.monadLift (m := BaseIO) (n := m) impl.state.get : m α)
    action state

/-- The direct owner path acquires the same non-reentrant lock used by `atomically`. -/
@[inline]
def lockOwner (cell : OwnerCell α) : BaseIO Unit :=
  (OwnerCell.toImpl cell).mutex.lock

/-- Read the cell after `lockOwner`. -/
@[inline]
def getOwner (cell : OwnerCell α) : BaseIO α :=
  (OwnerCell.toImpl cell).state.get

/-- Write the cell after `lockOwner`. -/
@[inline]
def setOwner (cell : OwnerCell α) (value : α) : BaseIO Unit :=
  (OwnerCell.toImpl cell).state.set value

/-- Release the lock acquired by `lockOwner`. -/
@[inline]
def unlockOwner (cell : OwnerCell α) : BaseIO Unit :=
  (OwnerCell.toImpl cell).mutex.unlock

end OwnerCell
end LeanIn.Sched
