module
public import Std.Sync.Basic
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

namespace OwnerCell

/-- Create one locked cell with the given state. -/
def new (value : α) : IO (OwnerCell α) := do
  let mutex ← Std.BaseMutex.new
  let state ← IO.mkRef value
  return OwnerCell.ofImpl ⟨mutex, state⟩

/-- Run a shared access under the cell's lock, releasing it even when the action fails. -/
def atomically [Monad m] [MonadLiftT BaseIO m] [MonadFinally m]
    (cell : OwnerCell α) (action : Std.AtomicT α m β) : m β := do
  let impl := OwnerCell.toImpl cell
  try
    liftM impl.mutex.lock
    action impl.state
  finally
    liftM impl.mutex.unlock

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
