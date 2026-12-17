module

import Std
import fixture
import LeanIn

open NativeSyncFixture

/-!
# NS3 — native semaphore/mutex ABI, arbitrary-precision permits and public Semaphore/Mutex/Cancel

The first group drives the exported semaphore and node C ABI directly with the read-only
`-DNATIVE_SYNC_TEST` probes, importing the shared sentinel declarations. The second group drives public
`Task.Sync.Semaphore`, `Task.Sync.Mutex` and `Cancel` operations on synchronized in-process fixtures: a fresh
executor, a carrier gate, recording push routes and public contexts. No private Lean field is read, and no
external service, clock or network is reached.
-/

namespace NativeSyncNs3

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def u8 (x : UInt8) : String := toString x.toNat

/-- The native semaphore core shell. -/
opaque SemCore : Type

@[extern "np_sync_sem_new"] opaque semNew (permits : Nat) : IO SemCore
@[extern "np_sync_sem_destroy"] opaque semDestroy (s : @& SemCore) : BaseIO Unit
@[extern "np_sync_sem_try_acquire"] opaque semTryAcquire (s : @& SemCore) : BaseIO UInt8
@[extern "np_sync_sem_release"] opaque semRelease (s : @& SemCore) : BaseIO (List Waiter)
@[extern "np_sync_sem_lock"] opaque semLock (s : @& SemCore) : BaseIO Unit
@[extern "np_sync_sem_unlock"] opaque semUnlock (s : @& SemCore) : BaseIO Unit
@[extern "np_sync_sem_try_acquire_locked"] opaque semTryAcquireLocked (s : @& SemCore) :
  BaseIO UInt8
@[extern "np_sync_sem_park_locked"] opaque semParkLocked
  (s : @& SemCore) (node : @& WaitNode) : BaseIO UInt8
@[extern "np_sync_sem_attach_node"] opaque semAttachNode
  (s : @& SemCore) (node : @& WaitNode) (waiter : Waiter) : BaseIO UInt8
@[extern "np_sync_sem_cancel_node"] opaque semCancelNode
  (s : @& SemCore) (node : @& WaitNode) : BaseIO (Option Waiter)

@[extern "np_sync_node_new"] opaque semNodeNew : IO WaitNode
@[extern "np_sync_node_destroy"] opaque semNodeDestroy (node : @& WaitNode) : BaseIO Unit

@[extern "np_sync_test_sem_class_ready"] opaque testSemClassReady : BaseIO UInt64
@[extern "np_sync_test_sem_finalizers"] opaque testSemFinalizers : BaseIO UInt64
@[extern "np_sync_test_sem_destroyed"] opaque testSemDestroyed (s : @& SemCore) : BaseIO UInt64
@[extern "np_sync_test_sem_waiters"] opaque testSemWaiters (s : @& SemCore) : BaseIO UInt64
@[extern "np_sync_test_sem_permits_low"] opaque testSemPermitsLow (s : @& SemCore) :
  BaseIO UInt64
@[extern "np_sync_test_sem_permits_zero"] opaque testSemPermitsZero (s : @& SemCore) :
  BaseIO UInt64
@[extern "np_sync_test_sem_permits_limbs"] opaque testSemPermitsLimbs (s : @& SemCore) :
  BaseIO UInt64
@[extern "np_sync_test_sem_permits_limb"] opaque testSemPermitsLimb
  (s : @& SemCore) (index : UInt64) : BaseIO UInt64

private def waiterListSummary (ws : List Waiter) : IO String := do
  let mut parts : List String := []
  for w in ws do
    let tag ← sentinelTag w
    let mt ← sentinelIsMt w
    parts := parts ++ [s!"{tag.toNat}:{mt.toNat}"]
  pure (String.intercalate "," parts)

private def attachSemWaiter (s : SemCore) (node : WaitNode) (tag : UInt64) :
    IO (UInt64 × UInt64 × UInt64) := do
  let w ← sentinelNew tag
  let mtBefore ← sentinelIsMt w
  let holder ← IO.mkRef (some w)
  let wPass ← match ← holder.get with
    | some x => pure x
    | none => throw (IO.userError "attach setup: missing waiter")
  let attached ← semAttachNode s node wPass
  let mtAfter ← match ← holder.get with
    | some x => sentinelIsMt x
    | none => pure 0
  holder.set none
  pure (UInt64.ofNat attached.toNat, mtBefore, mtAfter)

private partial def tryAcquireCount (s : SemCore) (n : Nat) : IO UInt64 := do
  if n == 0 then pure 0
  else do
    let r ← semTryAcquire s
    let rest ← tryAcquireCount s (n - 1)
    pure (UInt64.ofNat r.toNat + rest)

private def attachAndPark (s : SemCore) (node : WaitNode) (tag : UInt64) : IO UInt8 := do
  let (attached, _, _) ← attachSemWaiter s node tag
  if attached != 1 then
    throw (IO.userError s!"semaphore setup: attach returned {attached}")
  semLock s
  let parked ← semParkLocked s node
  semUnlock s
  pure parked

private def cancelKind (opt : Option Waiter) : String :=
  match opt with
  | none => "none"
  | some _ => "some"

-- Class, shell MT and the zero/small permit bounds ------------------------------------------------

private def phaseClass : IO Unit := do
  let s ← semNew 1
  let classReady ← testSemClassReady
  let shellMt ← testIsMt s
  let node ← semNodeNew
  let nodeMt ← testIsMt node
  let sClass ← testSemClassReady
  say (s!"ns3|case=class|semClassReady={u classReady}|semClassReadyAgain={u sClass}" ++
    s!"|semShellMt={u shellMt}|nodeShellMt={u nodeMt}|done=1")

-- Arbitrary-precision permit counts, carries and borrows ------------------------------------------

private def phasePermits : IO Unit := do
  let s0 ← semNew 0
  let zeroLow ← testSemPermitsLow s0
  let zeroLimbs ← testSemPermitsLimbs s0
  let zeroZero ← testSemPermitsZero s0
  let zeroAcquire ← semTryAcquire s0
  semLock s0
  let zeroLockedAcquire ← semTryAcquireLocked s0
  semUnlock s0
  let zeroRelease ← semRelease s0
  let zeroReleaseLen := zeroRelease.length
  let zeroReleaseLow ← testSemPermitsLow s0
  let zeroReleaseZero ← testSemPermitsZero s0
  let zeroAfterAcquire ← semTryAcquire s0
  let zeroAfterLow ← testSemPermitsLow s0
  let zeroAfterZero ← testSemPermitsZero s0

  let s3 ← semNew 3
  let smallLow0 ← testSemPermitsLow s3
  let smallLimbs0 ← testSemPermitsLimbs s3
  let smallZero0 ← testSemPermitsZero s3
  let smallAcquire ← semTryAcquire s3
  let smallLow1 ← testSemPermitsLow s3
  let smallRelease ← semRelease s3
  let smallReleaseLen := smallRelease.length
  let smallLow2 ← testSemPermitsLow s3

  let maxVal : Nat := 18446744073709551615
  let sMax ← semNew maxVal
  let maxLow0 ← testSemPermitsLow sMax
  let maxLimbs0 ← testSemPermitsLimbs sMax
  let maxZero0 ← testSemPermitsZero sMax
  let maxAcquire ← semTryAcquire sMax
  let maxLow1 ← testSemPermitsLow sMax
  let maxRelease1 ← semRelease sMax
  let maxRelease1Len := maxRelease1.length
  let maxLow2 ← testSemPermitsLow sMax
  let maxLimbs2 ← testSemPermitsLimbs sMax
  let maxRelease2 ← semRelease sMax
  let maxRelease2Len := maxRelease2.length
  let maxCarryLow ← testSemPermitsLow sMax
  let maxCarryLimbs ← testSemPermitsLimbs sMax
  let maxCarryLimb0 ← testSemPermitsLimb sMax 0
  let maxCarryZero ← testSemPermitsZero sMax
  let maxBorrowAcquire ← semTryAcquire sMax
  let maxBorrowLow ← testSemPermitsLow sMax
  let maxBorrowLimbs ← testSemPermitsLimbs sMax
  let maxBorrowLimb0 ← testSemPermitsLimb sMax 0
  let maxBorrowZero ← testSemPermitsZero sMax

  let sPow ← semNew ((2 : Nat) ^ 64)
  let powLow0 ← testSemPermitsLow sPow
  let powLimbs0 ← testSemPermitsLimbs sPow
  let powLimb0_0 ← testSemPermitsLimb sPow 0
  let powZero0 ← testSemPermitsZero sPow
  let powAcquire ← semTryAcquire sPow
  let powLow1 ← testSemPermitsLow sPow
  let powLimbs1 ← testSemPermitsLimbs sPow
  let powLimb0_1 ← testSemPermitsLimb sPow 0
  let powZero1 ← testSemPermitsZero sPow
  let powRelease ← semRelease sPow
  let powReleaseLen := powRelease.length
  let powLow2 ← testSemPermitsLow sPow
  let powLimbs2 ← testSemPermitsLimbs sPow
  let powLimb0_2 ← testSemPermitsLimb sPow 0

  let sPlus ← semNew ((2 : Nat) ^ 64 + 5)
  let plusLow0 ← testSemPermitsLow sPlus
  let plusLimbs0 ← testSemPermitsLimbs sPlus
  let plusLimb0_0 ← testSemPermitsLimb sPlus 0
  let plusZero0 ← testSemPermitsZero sPlus
  let plusFiveAcquires ← tryAcquireCount sPlus 5
  let plusLow5 ← testSemPermitsLow sPlus
  let plusLimbs5 ← testSemPermitsLimbs sPlus
  let plusLimb0_5 ← testSemPermitsLimb sPlus 0
  let plusSixth ← semTryAcquire sPlus
  let plusLow6 ← testSemPermitsLow sPlus
  let plusLimbs6 ← testSemPermitsLimbs sPlus
  let plusRelease ← semRelease sPlus
  let plusReleaseLen := plusRelease.length
  let plusLow7 ← testSemPermitsLow sPlus
  let plusLimbs7 ← testSemPermitsLimbs sPlus
  let plusLimb0_7 ← testSemPermitsLimb sPlus 0

  let multiMax : Nat := (2 : Nat) ^ 128 - 1
  let sMulti ← semNew multiMax
  let multiLow0 ← testSemPermitsLow sMulti
  let multiLimbs0 ← testSemPermitsLimbs sMulti
  let multiLimb0_0 ← testSemPermitsLimb sMulti 0
  let multiLimb1_0 ← testSemPermitsLimb sMulti 1
  let multiLimb2_0 ← testSemPermitsLimb sMulti 2
  let multiLimb3_0 ← testSemPermitsLimb sMulti 3
  let multiZero0 ← testSemPermitsZero sMulti
  let multiRelease ← semRelease sMulti
  let multiReleaseLen := multiRelease.length
  let multiRelLow ← testSemPermitsLow sMulti
  let multiRelLimbs ← testSemPermitsLimbs sMulti
  let multiRelLimb0 ← testSemPermitsLimb sMulti 0
  let multiRelLimb1 ← testSemPermitsLimb sMulti 1
  let multiRelLimb2 ← testSemPermitsLimb sMulti 2
  let multiRelZero ← testSemPermitsZero sMulti
  let multiAcquire ← semTryAcquire sMulti
  let multiAcqLow ← testSemPermitsLow sMulti
  let multiAcqLimbs ← testSemPermitsLimbs sMulti
  let multiAcqLimb0 ← testSemPermitsLimb sMulti 0
  let multiAcqLimb1 ← testSemPermitsLimb sMulti 1
  let multiAcqLimb2 ← testSemPermitsLimb sMulti 2
  let multiAcqZero ← testSemPermitsZero sMulti

  say (s!"ns3|case=permits|zeroLow={u zeroLow}|zeroLimbs={u zeroLimbs}" ++
    s!"|zeroZero={u zeroZero}|zeroAcquire={u8 zeroAcquire}" ++
    s!"|zeroLockedAcquire={u8 zeroLockedAcquire}|zeroReleaseLen={zeroReleaseLen}" ++
    s!"|zeroReleaseLow={u zeroReleaseLow}|zeroReleaseZero={u zeroReleaseZero}" ++
    s!"|zeroAfterAcquire={u8 zeroAfterAcquire}|zeroAfterLow={u zeroAfterLow}" ++
    s!"|zeroAfterZero={u zeroAfterZero}" ++
    s!"|smallLow0={u smallLow0}|smallLimbs0={u smallLimbs0}|smallZero0={u smallZero0}" ++
    s!"|smallAcquire={u8 smallAcquire}|smallLow1={u smallLow1}" ++
    s!"|smallReleaseLen={smallReleaseLen}|smallLow2={u smallLow2}" ++
    s!"|maxLow0={u maxLow0}|maxLimbs0={u maxLimbs0}|maxZero0={u maxZero0}" ++
    s!"|maxAcquire={u8 maxAcquire}|maxLow1={u maxLow1}" ++
    s!"|maxRelease1Len={maxRelease1Len}|maxLow2={u maxLow2}|maxLimbs2={u maxLimbs2}" ++
    s!"|maxRelease2Len={maxRelease2Len}|maxCarryLow={u maxCarryLow}" ++
    s!"|maxCarryLimbs={u maxCarryLimbs}|maxCarryLimb0={u maxCarryLimb0}" ++
    s!"|maxCarryZero={u maxCarryZero}|maxBorrowAcquire={u8 maxBorrowAcquire}" ++
    s!"|maxBorrowLow={u maxBorrowLow}|maxBorrowLimbs={u maxBorrowLimbs}" ++
    s!"|maxBorrowLimb0={u maxBorrowLimb0}|maxBorrowZero={u maxBorrowZero}" ++
    s!"|powLow0={u powLow0}|powLimbs0={u powLimbs0}|powLimb0_0={u powLimb0_0}" ++
    s!"|powZero0={u powZero0}|powAcquire={u8 powAcquire}|powLow1={u powLow1}" ++
    s!"|powLimbs1={u powLimbs1}|powLimb0_1={u powLimb0_1}|powZero1={u powZero1}" ++
    s!"|powReleaseLen={powReleaseLen}|powLow2={u powLow2}|powLimbs2={u powLimbs2}" ++
    s!"|powLimb0_2={u powLimb0_2}" ++
    s!"|plusLow0={u plusLow0}|plusLimbs0={u plusLimbs0}|plusLimb0_0={u plusLimb0_0}" ++
    s!"|plusZero0={u plusZero0}|plusFiveAcquires={u plusFiveAcquires}" ++
    s!"|plusLow5={u plusLow5}|plusLimbs5={u plusLimbs5}|plusLimb0_5={u plusLimb0_5}" ++
    s!"|plusSixth={u8 plusSixth}|plusLow6={u plusLow6}|plusLimbs6={u plusLimbs6}" ++
    s!"|plusReleaseLen={plusReleaseLen}|plusLow7={u plusLow7}" ++
    s!"|plusLimbs7={u plusLimbs7}|plusLimb0_7={u plusLimb0_7}" ++
    s!"|multiLow0={u multiLow0}|multiLimbs0={u multiLimbs0}" ++
    s!"|multiLimb0_0={u multiLimb0_0}|multiLimb1_0={u multiLimb1_0}" ++
    s!"|multiLimb2_0={u multiLimb2_0}|multiLimb3_0={u multiLimb3_0}" ++
    s!"|multiZero0={u multiZero0}|multiReleaseLen={multiReleaseLen}" ++
    s!"|multiRelLow={u multiRelLow}|multiRelLimbs={u multiRelLimbs}" ++
    s!"|multiRelLimb0={u multiRelLimb0}|multiRelLimb1={u multiRelLimb1}" ++
    s!"|multiRelLimb2={u multiRelLimb2}|multiRelZero={u multiRelZero}" ++
    s!"|multiAcquire={u8 multiAcquire}|multiAcqLow={u multiAcqLow}" ++
    s!"|multiAcqLimbs={u multiAcqLimbs}|multiAcqLimb0={u multiAcqLimb0}" ++
    s!"|multiAcqLimb1={u multiAcqLimb1}|multiAcqLimb2={u multiAcqLimb2}" ++
    s!"|multiAcqZero={u multiAcqZero}|done=1")

-- Release detaches its own batch, nodes TAKEN, descriptors held then finalized once -----------------

private def phaseReleaseBatch : IO Unit := do
  let _ ← sentinelReset
  let sA ← semNew 0
  let n1 ← semNodeNew
  let n2 ← semNodeNew
  let (a1, _, _) ← attachSemWaiter sA n1 9001
  let (a2, _, _) ← attachSemWaiter sA n2 9002
  if a1 != 1 || a2 != 1 then
    throw (IO.userError "release batch setup: attach was refused")
  semLock sA
  let p1 ← semParkLocked sA n1
  let p2 ← semParkLocked sA n2
  semUnlock sA
  if p1 != 0 || p2 != 0 then
    throw (IO.userError "release batch setup: park was refused")
  let sB ← semNew 0
  let nB ← semNodeNew
  let (aB, _, _) ← attachSemWaiter sB nB 9003
  if aB != 1 then throw (IO.userError "release batch setup: second attach was refused")
  semLock sB
  let pB ← semParkLocked sB nB
  semUnlock sB
  if pB != 0 then throw (IO.userError "release batch setup: second park was refused")
  let waitersBeforeA ← testSemWaiters sA
  let waitersBeforeB ← testSemWaiters sB
  let batchA ← semRelease sA
  let batchARef ← IO.mkRef batchA
  let batchACopy ← batchARef.get
  let batchALen := batchACopy.length
  let batchASummary ← waiterListSummary batchACopy
  let waitersAfterA ← testSemWaiters sA
  let lowAfterA ← testSemPermitsLow sA
  let zeroAfterA ← testSemPermitsZero sA
  let n1State ← testNodeState n1
  let n2State ← testNodeState n2
  let n1Linked ← testNodeLinked n1
  let n2Linked ← testNodeLinked n2
  let n1Kind ← testNodeListKind n1
  let n2Kind ← testNodeListKind n2
  let n1HasWaiter ← testNodeHasWaiter n1
  let n2HasWaiter ← testNodeHasWaiter n2
  let waitersBAfterA ← testSemWaiters sB
  let nBStateAfterA ← testNodeState nB
  let batchB ← semRelease sB
  let batchBRef ← IO.mkRef batchB
  let batchBCopy ← batchBRef.get
  let batchBLen := batchBCopy.length
  let batchBSummary ← waiterListSummary batchBCopy
  let waitersBAfterB ← testSemWaiters sB
  let lowAfterB ← testSemPermitsLow sB
  let secondA ← semRelease sA
  let secondALen := secondA.length
  let lowAfterSecond ← testSemPermitsLow sA
  let finWhileHeld ← sentinelFinalized
  batchARef.set []
  batchBRef.set []
  let finAfterDrop ← sentinelFinalized
  say (s!"ns3|case=releaseBatch|waitersBeforeA={u waitersBeforeA}" ++
    s!"|waitersBeforeB={u waitersBeforeB}|batchALen={batchALen}" ++
    s!"|batchASummary={batchASummary}|waitersAfterA={u waitersAfterA}" ++
    s!"|lowAfterA={u lowAfterA}|zeroAfterA={u zeroAfterA}" ++
    s!"|n1State={u n1State}|n2State={u n2State}|n1Linked={u n1Linked}" ++
    s!"|n2Linked={u n2Linked}|n1Kind={u n1Kind}|n2Kind={u n2Kind}" ++
    s!"|n1HasWaiter={u n1HasWaiter}|n2HasWaiter={u n2HasWaiter}" ++
    s!"|waitersBAfterA={u waitersBAfterA}|nBStateAfterA={u nBStateAfterA}" ++
    s!"|batchBLen={batchBLen}|batchBSummary={batchBSummary}" ++
    s!"|waitersBAfterB={u waitersBAfterB}|lowAfterB={u lowAfterB}" ++
    s!"|secondALen={secondALen}|lowAfterSecond={u lowAfterSecond}" ++
    s!"|finWhileHeld={u finWhileHeld}|finAfterDrop={u finAfterDrop}|done=1")

-- Attach acceptance and destroyed/cancelled refusals ----------------------------------------------

private def phaseAttach : IO Unit := do
  let _ ← sentinelReset
  let sLive ← semNew 0
  let nLive ← semNodeNew
  let (attachRes, mtBefore, mtAfter) ← attachSemWaiter sLive nLive 9101
  let stateAfterAttach ← testNodeState nLive
  let hasWaiterAfterAttach ← testNodeHasWaiter nLive
  let linkedAfterAttach ← testNodeLinked nLive
  let waitersAfterAttach ← testSemWaiters sLive
  let finAfterLiveAttach ← sentinelFinalized

  let sC ← semNew 0
  let nC ← semNodeNew
  let cancelPrep ← semCancelNode sC nC
  let stateAfterCancelPrep ← testNodeState nC
  let linkedAfterCancelPrep ← testNodeLinked nC
  let hasWaiterAfterCancelPrep ← testNodeHasWaiter nC
  let (attachC, mtCBefore, mtCAfter) ← attachSemWaiter sC nC 9102
  let finAfterAttachCancel ← sentinelFinalized
  let stateAfterAttachCancel ← testNodeState nC
  let hasWaiterAfterAttachCancel ← testNodeHasWaiter nC
  semLock sC
  let parkCancelledNode ← semParkLocked sC nC
  semUnlock sC
  let stateAfterParkCancel ← testNodeState nC
  let linkedAfterParkCancel ← testNodeLinked nC
  let waitersAfterParkCancel ← testSemWaiters sC

  let sD ← semNew 1
  semDestroy sD
  let nD ← semNodeNew
  let (attachD, mtDBefore, mtDAfter) ← attachSemWaiter sD nD 9103
  let finAfterAttachDestroyed ← sentinelFinalized
  let stateAfterAttachDestroyed ← testNodeState nD
  let hasWaiterAfterAttachDestroyed ← testNodeHasWaiter nD
  let destroyedProbe ← testSemDestroyed sD
  let waitersAfterDestroy ← testSemWaiters sD
  semLock sD
  let parkDestroyedNode ← semParkLocked sD nD
  semUnlock sD
  let stateAfterParkDestroyed ← testNodeState nD
  let linkedAfterParkDestroyed ← testNodeLinked nD
  semNodeDestroy nD
  let finAfterDestroyedNodeDrop ← sentinelFinalized
  semNodeDestroy nLive

  say (s!"ns3|case=attach|attachRes={u attachRes}|mtBefore={u mtBefore}" ++
    s!"|mtAfter={u mtAfter}|stateAfterAttach={u stateAfterAttach}" ++
    s!"|hasWaiterAfterAttach={u hasWaiterAfterAttach}" ++
    s!"|linkedAfterAttach={u linkedAfterAttach}" ++
    s!"|waitersAfterAttach={u waitersAfterAttach}" ++
    s!"|finAfterLiveAttach={u finAfterLiveAttach}" ++
    s!"|cancelPrepKind={cancelKind cancelPrep}" ++
    s!"|stateAfterCancelPrep={u stateAfterCancelPrep}" ++
    s!"|linkedAfterCancelPrep={u linkedAfterCancelPrep}" ++
    s!"|hasWaiterAfterCancelPrep={u hasWaiterAfterCancelPrep}" ++
    s!"|attachCancelRes={u attachC}|mtBeforeCancel={u mtCBefore}" ++
    s!"|mtAfterCancel={u mtCAfter}|finAfterAttachCancel={u finAfterAttachCancel}" ++
    s!"|stateAfterAttachCancel={u stateAfterAttachCancel}" ++
    s!"|hasWaiterAfterAttachCancel={u hasWaiterAfterAttachCancel}" ++
    s!"|parkCancelledNode={u8 parkCancelledNode}" ++
    s!"|stateAfterParkCancel={u stateAfterParkCancel}" ++
    s!"|linkedAfterParkCancel={u linkedAfterParkCancel}" ++
    s!"|waitersAfterParkCancel={u waitersAfterParkCancel}" ++
    s!"|attachDestroyedRes={u attachD}|mtBeforeDestroyed={u mtDBefore}" ++
    s!"|mtAfterDestroyed={u mtDAfter}|finAfterAttachDestroyed={u finAfterAttachDestroyed}" ++
    s!"|stateAfterAttachDestroyed={u stateAfterAttachDestroyed}" ++
    s!"|hasWaiterAfterAttachDestroyed={u hasWaiterAfterAttachDestroyed}" ++
    s!"|destroyedProbe={u destroyedProbe}|waitersAfterDestroy={u waitersAfterDestroy}" ++
    s!"|parkDestroyedNode={u8 parkDestroyedNode}" ++
    s!"|stateAfterParkDestroyed={u stateAfterParkDestroyed}" ++
    s!"|linkedAfterParkDestroyed={u linkedAfterParkDestroyed}" ++
    s!"|finAfterDestroyedNodeDrop={u finAfterDestroyedNodeDrop}|done=1")

-- Park/cancel phases and served/destroyed/cancelled park results ------------------------------------

private def phaseParkCancel : IO Unit := do
  let _ ← sentinelReset
  let sZ ← semNew 0
  let nZ ← semNodeNew
  let (aZ, _, _) ← attachSemWaiter sZ nZ 9201
  if aZ != 1 then throw (IO.userError "park/cancel setup: attach was refused")
  semLock sZ
  let parkZ ← semParkLocked sZ nZ
  let parkZSecond ← semParkLocked sZ nZ
  semUnlock sZ
  let zState ← testNodeState nZ
  let zLinked ← testNodeLinked nZ
  let zKind ← testNodeListKind nZ
  let zHasWaiter ← testNodeHasWaiter nZ
  let zWaiters ← testSemWaiters sZ
  let removedRef ← IO.mkRef (none : Option Waiter)
  let removed ← semCancelNode sZ nZ
  let (removedKind, removedTag, removedMt, finWhileHeld) ← match removed with
    | none => pure ("none", 0, 0, ← sentinelFinalized)
    | some w => do
        let tag ← sentinelTag w
        let mt ← sentinelIsMt w
        removedRef.set (some w)
        let fin ← sentinelFinalized
        pure ("some", tag, mt, fin)
  let zStateAfterCancel ← testNodeState nZ
  let zLinkedAfterCancel ← testNodeLinked nZ
  let zKindAfterCancel ← testNodeListKind nZ
  let zHasWaiterAfterCancel ← testNodeHasWaiter nZ
  let zWaitersAfterCancel ← testSemWaiters sZ
  let secondCancel ← semCancelNode sZ nZ
  let finAfterSecondCancel ← sentinelFinalized
  removedRef.set none
  let finAfterDrop ← sentinelFinalized

  -- A park with an available permit serves it (2), decrementing the count without linking.
  let sOne ← semNew 1
  let nOne ← semNodeNew
  let (aOne, _, _) ← attachSemWaiter sOne nOne 9202
  if aOne != 1 then throw (IO.userError "park served setup: attach was refused")
  semLock sOne
  let parkServed ← semParkLocked sOne nOne
  semUnlock sOne
  let servedState ← testNodeState nOne
  let servedLinked ← testNodeLinked nOne
  let servedHasWaiter ← testNodeHasWaiter nOne
  let servedWaiters ← testSemWaiters sOne
  let servedLow ← testSemPermitsLow sOne
  let servedZero ← testSemPermitsZero sOne
  let servedCancel ← semCancelNode sOne nOne
  let servedFinBeforeDrop ← sentinelFinalized
  semNodeDestroy nOne
  let servedFinAfterDrop ← sentinelFinalized

  -- A cancelled node is never linked.
  let sC ← semNew 0
  let nC ← semNodeNew
  let cancelC ← semCancelNode sC nC
  semLock sC
  let parkCancelled ← semParkLocked sC nC
  semUnlock sC
  let cancelledState ← testNodeState nC
  let cancelledLinked ← testNodeLinked nC
  let cancelledWaiters ← testSemWaiters sC

  -- A destroyed semaphore refuses the park and keeps the node unlinked.
  let _ ← sentinelReset
  let sD ← semNew 0
  let nD ← semNodeNew
  let (aD, _, _) ← attachSemWaiter sD nD 9203
  if aD != 1 then throw (IO.userError "park destroyed setup: attach was refused")
  semDestroy sD
  semLock sD
  let parkDestroyed ← semParkLocked sD nD
  semUnlock sD
  let destroyedState ← testNodeState nD
  let destroyedLinked ← testNodeLinked nD
  let destroyedWaiters ← testSemWaiters sD
  let destroyedFinBeforeDrop ← sentinelFinalized
  semNodeDestroy nD
  let destroyedFinAfterDrop ← sentinelFinalized

  -- Cancel is a no-op on a TAKEN detached node and on a DONE node.
  let _ ← sentinelReset
  let sT ← semNew 0
  let nT ← semNodeNew
  let (aT, _, _) ← attachSemWaiter sT nT 9204
  if aT != 1 then throw (IO.userError "park taken setup: attach was refused")
  semLock sT
  let parkT ← semParkLocked sT nT
  semUnlock sT
  if parkT != 0 then throw (IO.userError "park taken setup: park was refused")
  let batchT ← semRelease sT
  let batchTRef ← IO.mkRef batchT
  let takenState ← testNodeState nT
  let takenCancel ← semCancelNode sT nT
  let takenStateAfter ← testNodeState nT
  let takenFinBeforeDrop ← sentinelFinalized
  batchTRef.set []
  let takenFinAfterDrop ← sentinelFinalized
  let nDone ← semNodeNew
  semNodeDestroy nDone
  let doneState ← testNodeState nDone
  let doneCancel ← semCancelNode sT nDone
  let doneStateAfter ← testNodeState nDone

  say (s!"ns3|case=parkCancel|attachResZero={u aZ}|parkZero={u8 parkZ}" ++
    s!"|parkSecond={u8 parkZSecond}|zState={u zState}|zLinked={u zLinked}" ++
    s!"|zKind={u zKind}|zHasWaiter={u zHasWaiter}|zWaiters={u zWaiters}" ++
    s!"|removedKind={removedKind}|removedTag={u removedTag}|removedMt={u removedMt}" ++
    s!"|finWhileHeld={u finWhileHeld}|zStateAfterCancel={u zStateAfterCancel}" ++
    s!"|zLinkedAfterCancel={u zLinkedAfterCancel}" ++
    s!"|zKindAfterCancel={u zKindAfterCancel}" ++
    s!"|zHasWaiterAfterCancel={u zHasWaiterAfterCancel}" ++
    s!"|zWaitersAfterCancel={u zWaitersAfterCancel}" ++
    s!"|secondCancelKind={cancelKind secondCancel}" ++
    s!"|finAfterSecondCancel={u finAfterSecondCancel}|finAfterDrop={u finAfterDrop}" ++
    s!"|parkServed={u8 parkServed}|servedState={u servedState}" ++
    s!"|servedLinked={u servedLinked}|servedHasWaiter={u servedHasWaiter}" ++
    s!"|servedWaiters={u servedWaiters}|servedLow={u servedLow}" ++
    s!"|servedZero={u servedZero}|servedCancelKind={cancelKind servedCancel}" ++
    s!"|servedFinBeforeDrop={u servedFinBeforeDrop}" ++
    s!"|servedFinAfterDrop={u servedFinAfterDrop}" ++
    s!"|cancelCKind={cancelKind cancelC}|parkCancelled={u8 parkCancelled}" ++
    s!"|cancelledState={u cancelledState}|cancelledLinked={u cancelledLinked}" ++
    s!"|cancelledWaiters={u cancelledWaiters}" ++
    s!"|parkDestroyed={u8 parkDestroyed}|destroyedState={u destroyedState}" ++
    s!"|destroyedLinked={u destroyedLinked}|destroyedWaiters={u destroyedWaiters}" ++
    s!"|destroyedFinBeforeDrop={u destroyedFinBeforeDrop}" ++
    s!"|destroyedFinAfterDrop={u destroyedFinAfterDrop}" ++
    s!"|takenState={u takenState}|takenCancelKind={cancelKind takenCancel}" ++
    s!"|takenStateAfter={u takenStateAfter}" ++
    s!"|takenFinBeforeDrop={u takenFinBeforeDrop}" ++
    s!"|takenFinAfterDrop={u takenFinAfterDrop}" ++
    s!"|doneState={u doneState}|doneCancelKind={cancelKind doneCancel}" ++
    s!"|doneStateAfter={u doneStateAfter}|done=1")

-- Destroy idempotence and residual waiter drop; shell finalizer count and drop -----------------------

private structure DestroyObs where
  waitersBefore : UInt64
  finBeforeDestroy : UInt64
  finAfterDestroy : UInt64
  finAfterSecondDestroy : UInt64
  destroyed : UInt64
  waitersAfter : UInt64
  low : UInt64
  limbs : UInt64
  zero : UInt64
  n1State : UInt64
  n2State : UInt64
  n1Linked : UInt64
  n2Linked : UInt64
  n1HasWaiter : UInt64
  n2HasWaiter : UInt64
  n1Kind : UInt64
  n2Kind : UInt64

private def destroyScenario : IO DestroyObs := do
  let s ← semNew 0
  let n1 ← semNodeNew
  let n2 ← semNodeNew
  let (a1, _, _) ← attachSemWaiter s n1 9301
  let (a2, _, _) ← attachSemWaiter s n2 9302
  if a1 != 1 || a2 != 1 then
    throw (IO.userError "destroy setup: attach was refused")
  semLock s
  let p1 ← semParkLocked s n1
  let p2 ← semParkLocked s n2
  semUnlock s
  if p1 != 0 || p2 != 0 then
    throw (IO.userError "destroy setup: park was refused")
  let waitersBefore ← testSemWaiters s
  let finBeforeDestroy ← sentinelFinalized
  semDestroy s
  let finAfterDestroy ← sentinelFinalized
  let destroyed ← testSemDestroyed s
  let waitersAfter ← testSemWaiters s
  let low ← testSemPermitsLow s
  let limbs ← testSemPermitsLimbs s
  let zero ← testSemPermitsZero s
  let n1State ← testNodeState n1
  let n2State ← testNodeState n2
  let n1Linked ← testNodeLinked n1
  let n2Linked ← testNodeLinked n2
  let n1HasWaiter ← testNodeHasWaiter n1
  let n2HasWaiter ← testNodeHasWaiter n2
  let n1Kind ← testNodeListKind n1
  let n2Kind ← testNodeListKind n2
  semDestroy s
  let finAfterSecondDestroy ← sentinelFinalized
  pure { waitersBefore := waitersBefore, finBeforeDestroy := finBeforeDestroy,
         finAfterDestroy := finAfterDestroy, finAfterSecondDestroy := finAfterSecondDestroy,
         destroyed := destroyed, waitersAfter := waitersAfter, low := low, limbs := limbs,
         zero := zero, n1State := n1State, n2State := n2State, n1Linked := n1Linked,
         n2Linked := n2Linked, n1HasWaiter := n1HasWaiter, n2HasWaiter := n2HasWaiter,
         n1Kind := n1Kind, n2Kind := n2Kind }

private def phaseDestroy : IO Unit := do
  let _ ← sentinelReset
  let semFinBefore ← testSemFinalizers
  let nodeFinBefore ← testNodeFinalizers
  let obs ← destroyScenario
  let semFinAfter ← testSemFinalizers
  let nodeFinAfter ← testNodeFinalizers
  let finAfterHelper ← sentinelFinalized
  say (s!"ns3|case=destroy|waitersBefore={u obs.waitersBefore}" ++
    s!"|finBeforeDestroy={u obs.finBeforeDestroy}|finAfterDestroy={u obs.finAfterDestroy}" ++
    s!"|finAfterSecondDestroy={u obs.finAfterSecondDestroy}" ++
    s!"|finAfterHelper={u finAfterHelper}|destroyed={u obs.destroyed}" ++
    s!"|waitersAfter={u obs.waitersAfter}|low={u obs.low}|limbs={u obs.limbs}" ++
    s!"|zero={u obs.zero}|n1State={u obs.n1State}|n2State={u obs.n2State}" ++
    s!"|n1Linked={u obs.n1Linked}|n2Linked={u obs.n2Linked}" ++
    s!"|n1HasWaiter={u obs.n1HasWaiter}|n2HasWaiter={u obs.n2HasWaiter}" ++
    s!"|n1Kind={u obs.n1Kind}|n2Kind={u obs.n2Kind}" ++
    s!"|semFinalizersBefore={u semFinBefore}|semFinalizersAfter={u semFinAfter}" ++
    s!"|nodeFinalizersBefore={u nodeFinBefore}|nodeFinalizersAfter={u nodeFinAfter}|done=1")

private structure ShellObs where
  state : UInt64
  linked : UInt64
  waiters : UInt64
  finBefore : UInt64

private def shellScenario : IO ShellObs := do
  let s ← semNew 0
  let n ← semNodeNew
  let (a, _, _) ← attachSemWaiter s n 9401
  if a != 1 then throw (IO.userError "shell finalizer setup: attach was refused")
  semLock s
  let p ← semParkLocked s n
  semUnlock s
  if p != 0 then throw (IO.userError "shell finalizer setup: park was refused")
  let state ← testNodeState n
  let linked ← testNodeLinked n
  let finBefore ← sentinelFinalized
  let waiters ← testSemWaiters s
  pure { state := state, linked := linked, waiters := waiters, finBefore := finBefore }

private def phaseShellFinalizer : IO Unit := do
  let _ ← sentinelReset
  let semFinBefore ← testSemFinalizers
  let nodeFinBefore ← testNodeFinalizers
  let obs ← shellScenario
  let semFinAfter ← testSemFinalizers
  let nodeFinAfter ← testNodeFinalizers
  let sentAfter ← sentinelFinalized
  say (s!"ns3|case=shellFinalizer|state={u obs.state}|linked={u obs.linked}" ++
    s!"|waiters={u obs.waiters}|finBefore={u obs.finBefore}" ++
    s!"|semFinalizersBefore={u semFinBefore}|semFinalizersAfter={u semFinAfter}" ++
    s!"|nodeFinalizersBefore={u nodeFinBefore}|nodeFinalizersAfter={u nodeFinAfter}" ++
    s!"|sentAfter={u sentAfter}|done=1")

-- Public Semaphore/Mutex/Cancel boundary ---------------------------------------------------------

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256
private abbrev Atomic := LeanIn.Task.Async
private abbrev Item := LeanIn.Task.Item
private abbrev Ctx := LeanIn.Task.Ctx
private abbrev Cancel := LeanIn.Task.Cancel

private def listText (xs : List String) : String :=
  if xs.isEmpty then "none" else String.intercalate "," xs

private structure Event where
  state : Std.Mutex Bool
  cv : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private structure Counter where
  m : Std.Mutex Nat

private def Counter.new : IO Counter := do return { m := ← Std.Mutex.new 0 }
private def Counter.inc (c : Counter) : IO Unit := c.m.atomically do set ((← get) + 1)
private def Counter.value (c : Counter) : IO Nat := c.m.atomically do pure (← get)

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new : IO Rec := do return { m := ← Std.Mutex.new ([] : List (String × String)) }
private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do set ((k, v) :: (← get).filter (fun kv => kv.1 != k))
private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none => throw (IO.userError s!"missing observation: {k}")

private structure RouteLog where
  m : Std.Mutex (List Item)

private def RouteLog.new : IO RouteLog := do return { m := ← Std.Mutex.new ([] : List Item) }
private def RouteLog.push (log : RouteLog) : Item → BaseIO Unit :=
  fun it => log.m.atomically do modify (fun xs => xs ++ [it])
private def RouteLog.count (log : RouteLog) : IO Nat := log.m.atomically do pure (← get).length
private def RouteLog.take (log : RouteLog) : IO (List Item) :=
  log.m.atomically do
    let xs ← get
    set ([] : List Item)
    pure xs

private structure DoneLog where
  m : Std.Mutex (List String)

private def DoneLog.new : IO DoneLog := do return { m := ← Std.Mutex.new ([] : List String) }
private def DoneLog.add (d : DoneLog) (s : String) : IO Unit :=
  d.m.atomically do modify (fun xs => xs ++ [s])
private def DoneLog.entries (d : DoneLog) : IO (List String) := d.m.atomically do pure (← get)

private def actorItem {α : Type} (cancel : Cancel) (e : Ex) (a : Atomic α)
    (done : α → Ctx → IO Unit) : Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

private def actionItem (act : IO Unit) : Item := LeanIn.Task.Item.ofAction act

private def fireItems (xs : List Item) : IO Unit := do
  for it in xs do it.fire

private def phasePublicCancel : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriersFrom e 1 1
  try
    let rec ← Rec.new
    let semA ← LeanIn.Task.Sync.Semaphore.new 0
    let tokenA ← LeanIn.Task.Cancel.new
    let countA ← Counter.new
    let parkedBarrierA ← Event.new
    let barrier2A ← Event.new
    let barrier3A ← Event.new
    let doneA : Unit → Ctx → IO Unit := fun _ _ => do
      countA.inc
      rec.put "cancel.done" "done"
    e.pushPinnedRaw 1 (actorItem tokenA e (LeanIn.Task.Sync.Semaphore.acquire semA) doneA)
    e.pushPinnedRaw 1 (actionItem (Event.signal parkedBarrierA))
    Event.wait parkedBarrierA
    tokenA.cancel
    e.pushPinnedRaw 1 (actionItem (Event.signal barrier2A))
    Event.wait barrier2A
    let doneAfterCancel ← countA.value
    LeanIn.Task.Sync.Semaphore.release semA (LeanIn.Runtime.sharedPush e)
    e.pushPinnedRaw 1 (actionItem (Event.signal barrier3A))
    Event.wait barrier3A
    let doneAfterRelease ← countA.value
    let take1 ← LeanIn.Task.Sync.Semaphore.tryAcquire semA
    let take2 ← LeanIn.Task.Sync.Semaphore.tryAcquire semA

    let semB ← LeanIn.Task.Sync.Semaphore.new 0
    let tokenB ← LeanIn.Task.Cancel.new
    let countB ← Counter.new
    let parkedBarrierB ← Event.new
    let holdReleaseB ← Event.new
    let afterReleaseB ← Event.new
    let doneB : Unit → Ctx → IO Unit := fun _ _ => do
      countB.inc
      rec.put "race.done" "done"
    e.pushPinnedRaw 1 (actorItem tokenB e (LeanIn.Task.Sync.Semaphore.acquire semB) doneB)
    e.pushPinnedRaw 1 (actionItem (do
      Event.signal parkedBarrierB
      Event.wait holdReleaseB))
    Event.wait parkedBarrierB
    LeanIn.Task.Sync.Semaphore.release semB (LeanIn.Runtime.sharedPush e)
    tokenB.cancel
    Event.signal holdReleaseB
    e.pushPinnedRaw 1 (actionItem (Event.signal afterReleaseB))
    Event.wait afterReleaseB
    let raceDone ← countB.value
    let raceTake1 ← LeanIn.Task.Sync.Semaphore.tryAcquire semB
    let raceTake2 ← LeanIn.Task.Sync.Semaphore.tryAcquire semB
    say (s!"ns3|case=publicCancel|cancelDoneAfterCancel={doneAfterCancel}" ++
      s!"|cancelDoneAfterRelease={doneAfterRelease}" ++
      s!"|cancelPermitTaken={if take1 then 1 else 0}" ++
      s!"|cancelSecondAcquire={if take2 then 1 else 0}" ++
      s!"|raceDone={raceDone}" ++
      s!"|racePermitTaken={if raceTake1 then 1 else 0}" ++
      s!"|raceSecondAcquire={if raceTake2 then 1 else 0}|done=1")
  finally
    carriers.stop
    carriers.join

private def phasePublicMutex : IO Unit := do
  let m ← LeanIn.Task.Sync.Mutex.new
  let first ← LeanIn.Task.Sync.Mutex.tryLock m
  let second ← LeanIn.Task.Sync.Mutex.tryLock m
  let token ← LeanIn.Task.Cancel.new
  let waiterLog ← RouteLog.new
  let wakerLog ← RouteLog.new
  let doneLog ← DoneLog.new
  let done : Unit → Ctx → IO Unit := fun _ _ => doneLog.add "acquired"
  (LeanIn.Task.Sync.Mutex.lock m).step done
    (LeanIn.Task.Ctx.unbound token waiterLog.push)
  let beforeFire ← doneLog.entries
  LeanIn.Task.Sync.Mutex.unlock m wakerLog.push
  let waiterRoute ← waiterLog.count
  let wakerRoute ← wakerLog.count
  let beforeFireAfterUnlock ← doneLog.entries
  let items ← wakerLog.take
  fireItems items
  let afterFire ← doneLog.entries
  let heldTry ← LeanIn.Task.Sync.Mutex.tryLock m
  LeanIn.Task.Sync.Mutex.unlock m wakerLog.push
  let afterUnlockTry ← LeanIn.Task.Sync.Mutex.tryLock m
  say (s!"ns3|case=publicMutex|tryLockFirst={if first then 1 else 0}" ++
    s!"|tryLockSecond={if second then 1 else 0}" ++
    s!"|waiterRoute={waiterRoute}|wakerRoute={wakerRoute}" ++
    s!"|beforeFire={listText beforeFire}" ++
    s!"|beforeFireAfterUnlock={listText beforeFireAfterUnlock}" ++
    s!"|afterFire={listText afterFire}|doneCount={afterFire.length}" ++
    s!"|heldTryLock={if heldTry then 1 else 0}" ++
    s!"|afterUnlockTryLock={if afterUnlockTry then 1 else 0}|done=1")

public def main : IO UInt32 := do
  try
    phaseClass
    phasePermits
    phaseReleaseBatch
    phaseAttach
    phaseParkCancel
    phaseDestroy
    phaseShellFinalizer
    phasePublicCancel
    phasePublicMutex
    return 0
  catch err =>
    IO.eprintln s!"native-sync NS3 setup failure: {err}"
    return 2

end NativeSyncNs3

public def main : IO UInt32 := NativeSyncNs3.main
