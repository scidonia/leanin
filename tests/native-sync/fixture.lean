module

public import Std

/-!
# Shared declarations for the native sync core fixtures

The declarations below re-state the exported C ABI of `leanin-core/c/sync_core.c` and the read-only observation
functions compiled only with `-DNATIVE_SYNC_TEST`. The fixtures compile against a temporary native
build of that source and link it directly; no private Lean binding or field is imported.

`Sentinel` is a boxed Lean external object owned by the fixture's native shim. Its external class keeps a
finalizer counter, so a borrowed send, a stored waiter descriptor, a refused attach and a shell teardown
are observed as reference-count and finalizer-count changes rather than through internal fields. `Waiter`
is an alias for that descriptor type: the native core treats the descriptor as an opaque owned Lean value.
-/

namespace NativeSyncFixture

public section

/-- A boxed fixture object whose external finalizer increments a counter. -/
opaque Sentinel : Type

@[extern "ns_sentinel_new"] opaque sentinelNew (tag : UInt64) : IO Sentinel
@[extern "ns_sentinel_tag"] opaque sentinelTag (s : @& Sentinel) : BaseIO UInt64
@[extern "ns_sentinel_is_mt"] opaque sentinelIsMt (s : @& Sentinel) : BaseIO UInt64
@[extern "ns_sentinel_rc"] opaque sentinelRc (s : @& Sentinel) : BaseIO UInt64
@[extern "ns_sentinel_finalized"] opaque sentinelFinalized : BaseIO UInt64
@[extern "ns_sentinel_reset"] opaque sentinelReset : BaseIO Unit

/-- The native channel core shell. -/
opaque ChanCore : Type
/-- The native waiter node shell. -/
opaque WaitNode : Type
/-- The owned waiter descriptor carried by a node and returned by a wake or cancel. -/
abbrev Waiter := Sentinel

/-- The fast result of one native send attempt, matching the native constructor order. -/
inductive ChanSendFast where
  | closed
  | sentNoWake
  | full
  | sentWake (wakees : List Waiter)

/-- The fast result of one native receive attempt, matching the native constructor order. -/
inductive ChanRecvFast (α : Type) where
  | valueNoWake (value : α)
  | valueWake (value : α) (wakees : List Waiter)
  | empty
  | closed

instance : Nonempty ChanSendFast := ⟨.closed⟩
instance {α : Type} : Nonempty (ChanRecvFast α) := ⟨.empty⟩

@[extern "np_sync_chan_new"] opaque chanNew (capacity : Nat) : IO ChanCore
@[extern "np_sync_chan_destroy"] opaque chanDestroy (c : @& ChanCore) : BaseIO Unit
@[extern "np_sync_chan_try_send"] opaque chanTrySend {α : Type} (c : @& ChanCore)
  (v : @& α) : BaseIO ChanSendFast
@[extern "np_sync_chan_try_recv"] opaque chanTryRecv {α : Type} (c : @& ChanCore) :
  BaseIO (ChanRecvFast α)
@[extern "np_sync_chan_close"] opaque chanClose (c : @& ChanCore) : BaseIO (List Waiter)
@[extern "np_sync_chan_lock"] opaque chanLock (c : @& ChanCore) : BaseIO Unit
@[extern "np_sync_chan_unlock"] opaque chanUnlock (c : @& ChanCore) : BaseIO Unit
@[extern "np_sync_chan_send_ready_locked"] opaque chanSendReadyLocked (c : @& ChanCore) :
  BaseIO UInt8
@[extern "np_sync_chan_recv_ready_locked"] opaque chanRecvReadyLocked (c : @& ChanCore) :
  BaseIO UInt8
@[extern "np_sync_chan_park_send_locked"] opaque chanParkSendLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8
@[extern "np_sync_chan_park_recv_locked"] opaque chanParkRecvLocked
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8
@[extern "np_sync_chan_attach_node"] opaque chanAttachNode
  (c : @& ChanCore) (node : @& WaitNode) (waiter : Waiter) : BaseIO UInt8
@[extern "np_sync_chan_cancel_node"] opaque chanCancelNode
  (c : @& ChanCore) (node : @& WaitNode) : BaseIO (Option Waiter)

@[extern "np_sync_node_new"] opaque nodeNew : IO WaitNode
@[extern "np_sync_node_destroy"] opaque nodeDestroy (node : @& WaitNode) : BaseIO Unit

@[extern "np_sync_test_is_mt"] opaque testIsMt {α : Type} (o : @& α) : BaseIO UInt64
@[extern "np_sync_test_chan_class_ready"] opaque testChanClassReady : BaseIO UInt64
@[extern "np_sync_test_node_class_ready"] opaque testNodeClassReady : BaseIO UInt64
@[extern "np_sync_test_chan_finalizers"] opaque testChanFinalizers : BaseIO UInt64
@[extern "np_sync_test_node_finalizers"] opaque testNodeFinalizers : BaseIO UInt64
@[extern "np_sync_test_chan_cap_low"] opaque testChanCapLow (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_cap_unbounded"] opaque testChanCapUnbounded (c : @& ChanCore) :
  BaseIO UInt64
@[extern "np_sync_test_chan_ring_cap"] opaque testChanRingCap (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_size"] opaque testChanSize (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_head"] opaque testChanHead (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_tail"] opaque testChanTail (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_closed"] opaque testChanClosed (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_destroyed"] opaque testChanDestroyed (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_senders"] opaque testChanSenders (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_chan_receivers"] opaque testChanReceivers (c : @& ChanCore) : BaseIO UInt64
@[extern "np_sync_test_node_state"] opaque testNodeState (n : @& WaitNode) : BaseIO UInt64
@[extern "np_sync_test_node_has_waiter"] opaque testNodeHasWaiter (n : @& WaitNode) :
  BaseIO UInt64
@[extern "np_sync_test_node_list_kind"] opaque testNodeListKind (n : @& WaitNode) :
  BaseIO UInt64
@[extern "np_sync_test_node_linked"] opaque testNodeLinked (n : @& WaitNode) : BaseIO UInt64
@[extern "np_sync_test_node_seq"] opaque testNodeSeq (n : @& WaitNode) : BaseIO UInt64

end

end NativeSyncFixture
