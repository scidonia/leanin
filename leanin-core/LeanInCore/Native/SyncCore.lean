module

public import Std

public section
/-!
# Native sync-core bindings

The opaque native shells, result types and `@[extern]` bindings of `c/sync_core.c`: the channel ring and its
waiter lists, the semaphore permit count and waiter list, and the shared waiter-node shell. The waiter
descriptor carried by a native node and detached into a wake batch is a type parameter `w`, so these bindings
name no caller-side descriptor type; the C names and ABI are unchanged. No binding here encodes wake-route,
cancellation or lifecycle policy.
-/

namespace LeanInCore.Native.SyncCore

/-- The native state behind a channel: a pthread mutex, the bounded FIFO ring, the closed bit and the
intrusive sender and receiver waiter lists. -/
opaque ChanCore : Type

/-- The native state behind a semaphore (and a one-permit mutex): a pthread mutex, an arbitrary-width
permit count and one intrusive waiter list. -/
opaque SemCore : Type

/-- The shell behind a parked operation's native waiter node. -/
opaque WaitNode : Type

/-- The fast result of one native send attempt. `sentWake` carries this operation's own detached receiver
batch. -/
inductive ChanSendFast (w : Type) where
  | closed
  | sentNoWake
  | full
  | sentWake (wakees : List w)

/-- The fast result of one native receive attempt. A value result carries this operation's own detached sender
batch when one was taken. -/
inductive ChanRecvFast (α w : Type) where
  | valueNoWake (value : α)
  | valueWake (value : α) (wakees : List w)
  | empty
  | closed

instance {w : Type} : Nonempty (ChanSendFast w) := ⟨.closed⟩
instance {α w : Type} : Nonempty (ChanRecvFast α w) := ⟨.empty⟩

/-- Allocate a channel core for `capacity`, refusing zero. Allocation failure is a typed `IO.Error`. -/
@[extern "np_sync_chan_new"] opaque chanNew (capacity : Nat) : IO ChanCore

/-- The idempotent teardown tombstone: drain the ring and waiter lists once and free nothing of the shell. -/
@[extern "np_sync_chan_destroy"] opaque chanDestroy (c : @& ChanCore) : BaseIO Unit

/-- One native send attempt. The borrowed value is marked and retained only when the send enqueues it; a full
or closed channel leaves the borrow untouched. -/
@[extern "np_sync_chan_try_send"] opaque chanTrySend {α w : Type} (c : @& ChanCore)
  (v : @& α) : BaseIO (ChanSendFast w)

/-- One native receive attempt, moving one owned value out and detaching all parked senders on success. -/
@[extern "np_sync_chan_try_recv"] opaque chanTryRecv {α w : Type} (c : @& ChanCore) :
  BaseIO (ChanRecvFast α w)

/-- Close the channel: idempotent, detaching both waiter lists into this call's own batch on the first close. -/
@[extern "np_sync_chan_close"] opaque chanClose {w : Type} (c : @& ChanCore) : BaseIO (List w)

/-- Take the native core lock for the slow park path. -/
@[extern "np_sync_chan_lock"] opaque chanLock (c : @& ChanCore) : BaseIO Unit

/-- Release the native core lock taken by `chanLock`. -/
@[extern "np_sync_chan_unlock"] opaque chanUnlock (c : @& ChanCore) : BaseIO Unit

/-- Read-only send readiness under the core lock: `0` full/open, `1` closed, `2` room. -/
@[extern "np_sync_chan_send_ready_locked"] opaque chanSendReadyLocked (c : @& ChanCore) :
  BaseIO UInt8

/-- Read-only receive readiness under the core lock: `0` empty/open, `1` closed, `2` value. -/
@[extern "np_sync_chan_recv_ready_locked"] opaque chanRecvReadyLocked (c : @& ChanCore) :
  BaseIO UInt8

/-- Park a sender node under the core lock: `0` linked, `1` cancelled/destroyed, `2` closed. -/
@[extern "np_sync_chan_park_send_locked"] opaque chanParkSendLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8

/-- Park a receiver node under the core lock: `0` linked, `1` cancelled/destroyed, `2` closed. -/
@[extern "np_sync_chan_park_recv_locked"] opaque chanParkRecvLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8

/-- Attach the owned immutable waiter descriptor to a `PREPARING` node under the core lock. Returns `1` when
stored; on any refusal the handed descriptor is dropped once and `0` is returned. -/
@[extern "np_sync_chan_attach_node"] opaque chanAttachNode {w : Type}
  (c : @& ChanCore) (node : @& WaitNode) (waiter : w) : BaseIO UInt8

/-- Cancel a node under the core lock, returning the removed waiter descriptor when it was parked. -/
@[extern "np_sync_chan_cancel_node"] opaque chanCancelNode {w : Type}
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO (Option w)

/-- Allocate a semaphore core with `permits` available, preserving the full width of the Lean `Nat`.
Allocation failure is a typed `IO.Error`. -/
@[extern "np_sync_sem_new"] opaque semNew (permits : Nat) : IO SemCore

/-- The idempotent teardown tombstone: detach the waiter list and drop the permit storage once. -/
@[extern "np_sync_sem_destroy"] opaque semDestroy (s : @& SemCore) : BaseIO Unit

/-- One native try-acquire: `1` acquired (count -1), `0` none. -/
@[extern "np_sync_sem_try_acquire"] opaque semTryAcquire (s : @& SemCore) : BaseIO UInt8

/-- Return one permit and detach the whole waiter list into this call's own batch. -/
@[extern "np_sync_sem_release"] opaque semRelease {w : Type} (s : @& SemCore) : BaseIO (List w)

/-- Take the native core lock for the slow park path. -/
@[extern "np_sync_sem_lock"] opaque semLock (s : @& SemCore) : BaseIO Unit

/-- Release the native core lock taken by `semLock`. -/
@[extern "np_sync_sem_unlock"] opaque semUnlock (s : @& SemCore) : BaseIO Unit

/-- Try one permit under the core lock: `1` acquired (count -1), `0` none. -/
@[extern "np_sync_sem_try_acquire_locked"] opaque semTryAcquireLocked
  (s : @& SemCore) : BaseIO UInt8

/-- Park or serve under the core lock: `0` linked as PARKED, `1` cancelled/destroyed, `2` permit served
(count -1). -/
@[extern "np_sync_sem_park_locked"] opaque semParkLocked
  (s : @& SemCore) (node : @& WaitNode) : BaseIO UInt8

/-- Attach the owned immutable waiter descriptor to a `PREPARING` node under the core lock. Returns `1` when
stored; on any refusal the handed descriptor is dropped once and `0` is returned. -/
@[extern "np_sync_sem_attach_node"] opaque semAttachNode {w : Type}
  (s : @& SemCore) (node : @& WaitNode) (waiter : w) : BaseIO UInt8

/-- Cancel a node under the core lock, returning the removed waiter descriptor when it was parked. -/
@[extern "np_sync_sem_cancel_node"] opaque semCancelNode {w : Type}
  (s : @& SemCore) (node : @& WaitNode) : BaseIO (Option w)

/-- Allocate an empty `PREPARING` waiter-node shell. -/
@[extern "np_sync_node_new"] opaque nodeNew : IO WaitNode

/-- Drop a node's owned waiter descriptor once if still attached; idempotent and unlinks a linked node. -/
@[extern "np_sync_node_destroy"] opaque nodeDestroy (node : @& WaitNode) : BaseIO Unit

end LeanInCore.Native.SyncCore
end
