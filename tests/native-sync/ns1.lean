module

import Std
import fixture

open NativeSyncFixture

/-!
# NS1 — native channel ABI ownership, marking, capacity growth and teardown

The fixture drives the exported channel and node C ABI directly, together with the read-only
`-DNATIVE_SYNC_TEST` probes. Values and waiter descriptors are boxed `Sentinel` objects whose external
finalizer increments a counter, so retain and release counts are observed through the probe counters.
All capacity and ring cases are deterministic single-threaded sequences.
-/

namespace NativeSyncNs1

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def sendText : ChanSendFast → String
  | .closed => "closed"
  | .sentNoWake => "sentNoWake"
  | .full => "full"
  | .sentWake ws => s!"sentWake:{ws.length}"

private def recvNatText (c : ChanCore) : IO String := do
  match ← chanTryRecv (α := Nat) c with
  | .valueNoWake v => pure s!"value:{v}"
  | .valueWake v ws => pure s!"valueWake:{v}:{ws.length}"
  | .empty => pure "empty"
  | .closed => pure "closed"

private def recvNats (c : ChanCore) (n : Nat) : IO (List String) := do
  let mut acc : List String := []
  for _ in List.range n do
    acc := acc ++ [← recvNatText c]
  pure acc

private def seqText (xs : List String) : String := String.intercalate "," xs

private structure BorrowObs where
  result : String
  mtBefore : UInt64
  mtAfter : UInt64
  rcBefore : UInt64
  rcAfter : UInt64

private def borrowedSend (c : ChanCore) (tag : UInt64) : IO BorrowObs := do
  let s ← sentinelNew tag
  let mtBefore ← sentinelIsMt s
  let rcBefore ← sentinelRc s
  let r ← chanTrySend c s
  let mtAfter ← sentinelIsMt s
  let rcAfter ← sentinelRc s
  pure { result := sendText r, mtBefore := mtBefore, mtAfter := mtAfter,
         rcBefore := rcBefore, rcAfter := rcAfter }

private structure RecvSentinelObs where
  result : String
  tag : UInt64
  mt : UInt64
  rc : UInt64

private def recvSentinel (c : ChanCore) : IO RecvSentinelObs := do
  match ← chanTryRecv (α := Sentinel) c with
  | .valueNoWake v =>
      let tag ← sentinelTag v
      let mt ← sentinelIsMt v
      let rc ← sentinelRc v
      pure { result := "valueNoWake", tag := tag, mt := mt, rc := rc }
  | .valueWake v ws =>
      let tag ← sentinelTag v
      let mt ← sentinelIsMt v
      let rc ← sentinelRc v
      pure { result := s!"valueWake:{ws.length}", tag := tag, mt := mt, rc := rc }
  | .empty => pure { result := "empty", tag := 0, mt := 0, rc := 0 }
  | .closed => pure { result := "closed", tag := 0, mt := 0, rc := 0 }

private def zeroNewKind : IO (String × UInt64) := do
  try
    let _ ← chanNew 0
    pure ("accepted", 0)
  catch e =>
    match e with
    | .userError msg =>
        let mentions := if (msg.splitOn "capacity 0").length > 1 then (1 : UInt64) else 0
        pure ("userError", mentions)
    | _ => pure ("otherError", 0)

private structure CloseObs where
  close1Len : Nat
  closedAfterClose : UInt64
  sizeAfterClose : UInt64
  headAfterClose : UInt64
  tailAfterClose : UInt64
  ringAfterClose : UInt64
  lateSend : String
  drain1 : String
  drain2 : String
  drain3 : String
  sizeAfterDrain : UInt64
  headAfterDrain : UInt64
  tailAfterDrain : UInt64
  ringAfterDrain : UInt64
  close2Len : Nat

private def closeDrainScenario : IO CloseObs := do
  let ch ← chanNew 2
  let first := sendText (← chanTrySend ch 11)
  let second := sendText (← chanTrySend ch 22)
  if first != "sentNoWake" || second != "sentNoWake" then
    throw (IO.userError s!"closeDrain setup: sends returned {first}/{second}")
  let close1 ← chanClose ch
  let closedAfterClose ← testChanClosed ch
  let sizeAfterClose ← testChanSize ch
  let headAfterClose ← testChanHead ch
  let tailAfterClose ← testChanTail ch
  let ringAfterClose ← testChanRingCap ch
  let lateSend := sendText (← chanTrySend ch 33)
  let drain1 ← recvNatText ch
  let drain2 ← recvNatText ch
  let drain3 ← recvNatText ch
  let sizeAfterDrain ← testChanSize ch
  let headAfterDrain ← testChanHead ch
  let tailAfterDrain ← testChanTail ch
  let ringAfterDrain ← testChanRingCap ch
  let close2 ← chanClose ch
  pure { close1Len := close1.length, closedAfterClose := closedAfterClose,
         sizeAfterClose := sizeAfterClose, headAfterClose := headAfterClose,
         tailAfterClose := tailAfterClose, ringAfterClose := ringAfterClose,
         lateSend := lateSend, drain1 := drain1, drain2 := drain2, drain3 := drain3,
         sizeAfterDrain := sizeAfterDrain, headAfterDrain := headAfterDrain,
         tailAfterDrain := tailAfterDrain, ringAfterDrain := ringAfterDrain,
         close2Len := close2.length }

private structure DestroyObs where
  sentBeforeDestroy : UInt64
  sentAfterDestroy : UInt64
  sentAfterSecondDestroy : UInt64
  chanDestroyed : UInt64
  chanClosed : UInt64
  chanSize : UInt64
  chanHead : UInt64
  chanTail : UInt64
  chanRing : UInt64
  chanSenders : UInt64
  chanReceivers : UInt64
  nodeState : UInt64
  nodeLinked : UInt64
  nodeHasWaiter : UInt64
  nodeListKind : UInt64
  nodeFinalizedAfter : UInt64

private def destroyScenario : IO DestroyObs := do
  let ch ← chanNew 3
  let _ ← borrowedSend ch 1100
  let _ ← borrowedSend ch 1101
  let node ← nodeNew
  let waiter ← sentinelNew 1102
  let attached ← chanAttachNode ch node waiter
  if attached != 1 then
    throw (IO.userError s!"destroy setup: attach returned {attached}")
  chanLock ch
  let parked ← chanParkSendLocked ch node
  chanUnlock ch
  if parked != 0 then
    throw (IO.userError s!"destroy setup: park returned {parked}")
  let sentBeforeDestroy ← sentinelFinalized
  chanDestroy ch
  let sentAfterDestroy ← sentinelFinalized
  let chanDestroyed ← testChanDestroyed ch
  let chanClosed ← testChanClosed ch
  let chanSize ← testChanSize ch
  let chanHead ← testChanHead ch
  let chanTail ← testChanTail ch
  let chanRing ← testChanRingCap ch
  let chanSenders ← testChanSenders ch
  let chanReceivers ← testChanReceivers ch
  let nodeState ← testNodeState node
  let nodeLinked ← testNodeLinked node
  let nodeHasWaiter ← testNodeHasWaiter node
  let nodeListKind ← testNodeListKind node
  chanDestroy ch
  let sentAfterSecondDestroy ← sentinelFinalized
  let _ ← nodeDestroy node
  let nodeFinalizedAfter ← testNodeFinalizers
  pure { sentBeforeDestroy := sentBeforeDestroy, sentAfterDestroy := sentAfterDestroy,
         sentAfterSecondDestroy := sentAfterSecondDestroy, chanDestroyed := chanDestroyed,
         chanClosed := chanClosed, chanSize := chanSize, chanHead := chanHead,
         chanTail := chanTail, chanRing := chanRing, chanSenders := chanSenders,
         chanReceivers := chanReceivers, nodeState := nodeState, nodeLinked := nodeLinked,
         nodeHasWaiter := nodeHasWaiter, nodeListKind := nodeListKind,
         nodeFinalizedAfter := nodeFinalizedAfter }

private def shellOnlyScenario : IO Unit := do
  let ch ← chanNew 2
  let a ← borrowedSend ch 1200
  let b ← borrowedSend ch 1201
  if a.result != "sentNoWake" || b.result != "sentNoWake" then
    throw (IO.userError "shellOnly setup: borrowed sends were not accepted")

private def sendNatsReturns (c : ChanCore) (xs : List Nat) : IO (List String) := do
  let mut out : List String := []
  for x in xs do
    out := out ++ [sendText (← chanTrySend c x)]
  pure out

public def main : IO UInt32 := do
  try
    -- Classes, shells and node shell basics.
    let chClass ← chanNew 2
    let nodeShell ← nodeNew
    say (s!"ns1|case=class|chanClassReady={u (← testChanClassReady)}" ++
      s!"|nodeClassReady={u (← testNodeClassReady)}" ++
      s!"|chanIsMt={u (← testIsMt chClass)}|nodeIsMt={u (← testIsMt nodeShell)}" ++
      s!"|nodeSeq={u (← testNodeSeq nodeShell)}|done=1")

    -- new(0), enormous capacity, and small finite bounds.
    let (zeroKind, zeroMentions) ← zeroNewKind
    let huge ← chanNew ((2 : Nat) ^ 64 + 5)
    let hugeUnbounded ← testChanCapUnbounded huge
    let hugeCapLow ← testChanCapLow huge
    let hugeRingCap ← testChanRingCap huge
    let hugeSize ← testChanSize huge
    let hugeHead ← testChanHead huge
    let hugeTail ← testChanTail huge
    let hugeSend := sendText (← chanTrySend huge 7)
    let hugeSizeAfter ← testChanSize huge
    let cap5 ← chanNew 5
    let cap5Low ← testChanCapLow cap5
    let cap5Ring ← testChanRingCap cap5
    let cap5Unbounded ← testChanCapUnbounded cap5
    let cap1 ← chanNew 1
    let cap1Low ← testChanCapLow cap1
    let cap1Ring ← testChanRingCap cap1
    let cap1Send := sendText (← chanTrySend cap1 10)
    let cap1Size ← testChanSize cap1
    let cap1Head ← testChanHead cap1
    let cap1Tail ← testChanTail cap1
    let cap1Full := sendText (← chanTrySend cap1 11)
    let cap1Recv1 ← recvNatText cap1
    let cap1Recv2 ← recvNatText cap1
    let cap1SizeAfter ← testChanSize cap1
    say (s!"ns1|case=new|zeroKind={zeroKind}|zeroMentions={u zeroMentions}" ++
      s!"|hugeUnbounded={u hugeUnbounded}|hugeCapLow={u hugeCapLow}" ++
      s!"|hugeRingCap={u hugeRingCap}|hugeSize={u hugeSize}" ++
      s!"|hugeHead={u hugeHead}|hugeTail={u hugeTail}|hugeSend={hugeSend}" ++
      s!"|hugeSizeAfter={u hugeSizeAfter}|cap5Low={u cap5Low}|cap5Ring={u cap5Ring}" ++
      s!"|cap5Unbounded={u cap5Unbounded}|cap1Low={u cap1Low}|cap1Ring={u cap1Ring}" ++
      s!"|cap1Send={cap1Send}|cap1Size={u cap1Size}|cap1Head={u cap1Head}" ++
      s!"|cap1Tail={u cap1Tail}|cap1Full={cap1Full}|cap1Recv1={cap1Recv1}" ++
      s!"|cap1Recv2={cap1Recv2}|cap1SizeAfter={u cap1SizeAfter}|done=1")

    -- Finite cap enforcement, ring growth with a non-zero head, and FIFO order.
    let ch ← chanNew 12
    let capLow ← testChanCapLow ch
    let initRing ← testChanRingCap ch
    let initSize ← testChanSize ch
    let initHead ← testChanHead ch
    let initTail ← testChanTail ch
    let _ ← sendNatsReturns ch [1, 2, 3, 4, 5, 6]
    let after6Size ← testChanSize ch
    let after6Head ← testChanHead ch
    let after6Tail ← testChanTail ch
    let after6Ring ← testChanRingCap ch
    let drained1 ← recvNats ch 3
    let afterDrainSize ← testChanSize ch
    let afterDrainHead ← testChanHead ch
    let afterDrainTail ← testChanTail ch
    let afterDrainRing ← testChanRingCap ch
    let _ ← sendNatsReturns ch [7, 8, 9, 10, 11]
    let after11Size ← testChanSize ch
    let after11Head ← testChanHead ch
    let after11Tail ← testChanTail ch
    let after11Ring ← testChanRingCap ch
    let send12 := sendText (← chanTrySend ch 12)
    let after12Size ← testChanSize ch
    let after12Head ← testChanHead ch
    let after12Tail ← testChanTail ch
    let after12Ring ← testChanRingCap ch
    let _ ← sendNatsReturns ch [13, 14, 15]
    let after15Size ← testChanSize ch
    let after15Head ← testChanHead ch
    let after15Tail ← testChanTail ch
    let after15Ring ← testChanRingCap ch
    let after15CapLow ← testChanCapLow ch
    let fullSend := sendText (← chanTrySend ch 16)
    let afterFullSize ← testChanSize ch
    let afterFullHead ← testChanHead ch
    let afterFullTail ← testChanTail ch
    let afterFullRing ← testChanRingCap ch
    let drainedAll ← recvNats ch 12
    let afterAllSize ← testChanSize ch
    let afterAllHead ← testChanHead ch
    let afterAllTail ← testChanTail ch
    let afterAllRing ← testChanRingCap ch
    let emptyAfter ← recvNatText ch
    say (s!"ns1|case=growth|capLow={u capLow}|initRing={u initRing}" ++
      s!"|initSize={u initSize}|initHead={u initHead}|initTail={u initTail}" ++
      s!"|after6Size={u after6Size}|after6Head={u after6Head}|after6Tail={u after6Tail}" ++
      s!"|after6Ring={u after6Ring}|drained1={seqText drained1}" ++
      s!"|afterDrainSize={u afterDrainSize}|afterDrainHead={u afterDrainHead}" ++
      s!"|afterDrainTail={u afterDrainTail}|afterDrainRing={u afterDrainRing}" ++
      s!"|after11Size={u after11Size}|after11Head={u after11Head}" ++
      s!"|after11Tail={u after11Tail}|after11Ring={u after11Ring}" ++
      s!"|send12={send12}|after12Size={u after12Size}|after12Head={u after12Head}" ++
      s!"|after12Tail={u after12Tail}|after12Ring={u after12Ring}" ++
      s!"|after15Size={u after15Size}|after15Head={u after15Head}" ++
      s!"|after15Tail={u after15Tail}|after15Ring={u after15Ring}" ++
      s!"|after15CapLow={u after15CapLow}|fullSend={fullSend}" ++
      s!"|afterFullSize={u afterFullSize}|afterFullHead={u afterFullHead}" ++
      s!"|afterFullTail={u afterFullTail}|afterFullRing={u afterFullRing}" ++
      s!"|drainedAll={seqText drainedAll}|afterAllSize={u afterAllSize}" ++
      s!"|afterAllHead={u afterAllHead}|afterAllTail={u afterAllTail}" ++
      s!"|afterAllRing={u afterAllRing}|emptyAfter={emptyAfter}|done=1")

    -- Borrowed send marking/retention, receive move, and refusal untouched borrows.
    let _ ← sentinelReset
    let ownCh ← chanNew 1
    let acceptFinalBefore ← sentinelFinalized
    let accept ← borrowedSend ownCh 1001
    let acceptFinalAfter ← sentinelFinalized
    let fullFinalBefore ← sentinelFinalized
    let fullObs ← borrowedSend ownCh 1002
    let fullFinalAfter ← sentinelFinalized
    let recvFinalBefore ← sentinelFinalized
    let recvObs ← recvSentinel ownCh
    let recvFinalAfter ← sentinelFinalized
    let closeObs ← chanClose ownCh
    let closedFinalBefore ← sentinelFinalized
    let closedObs ← borrowedSend ownCh 1003
    let closedFinalAfter ← sentinelFinalized
    say (s!"ns1|case=ownership|acceptResult={accept.result}" ++
      s!"|acceptMtBefore={u accept.mtBefore}|acceptMtAfter={u accept.mtAfter}" ++
      s!"|acceptRcBefore={u accept.rcBefore}|acceptRcAfter={u accept.rcAfter}" ++
      s!"|acceptFinalBefore={u acceptFinalBefore}|acceptFinalAfter={u acceptFinalAfter}" ++
      s!"|fullResult={fullObs.result}|fullMtBefore={u fullObs.mtBefore}" ++
      s!"|fullMtAfter={u fullObs.mtAfter}|fullRcBefore={u fullObs.rcBefore}" ++
      s!"|fullRcAfter={u fullObs.rcAfter}|fullFinalBefore={u fullFinalBefore}" ++
      s!"|fullFinalAfter={u fullFinalAfter}|recvResult={recvObs.result}" ++
      s!"|recvTag={u recvObs.tag}|recvMt={u recvObs.mt}|recvRc={u recvObs.rc}" ++
      s!"|recvFinalBefore={u recvFinalBefore}|recvFinalAfter={u recvFinalAfter}" ++
      s!"|closeLen={closeObs.length}|closedResult={closedObs.result}" ++
      s!"|closedMtBefore={u closedObs.mtBefore}|closedMtAfter={u closedObs.mtAfter}" ++
      s!"|closedRcBefore={u closedObs.rcBefore}|closedRcAfter={u closedObs.rcAfter}" ++
      s!"|closedFinalBefore={u closedFinalBefore}|closedFinalAfter={u closedFinalAfter}|done=1")

    -- Close drains buffered values before closed, and repeated close is empty.
    let cd ← closeDrainScenario
    say (s!"ns1|case=closeDrain|close1Len={cd.close1Len}" ++
      s!"|closedAfterClose={u cd.closedAfterClose}|sizeAfterClose={u cd.sizeAfterClose}" ++
      s!"|headAfterClose={u cd.headAfterClose}|tailAfterClose={u cd.tailAfterClose}" ++
      s!"|ringAfterClose={u cd.ringAfterClose}|lateSend={cd.lateSend}" ++
      s!"|drain1={cd.drain1}|drain2={cd.drain2}|drain3={cd.drain3}" ++
      s!"|sizeAfterDrain={u cd.sizeAfterDrain}|headAfterDrain={u cd.headAfterDrain}" ++
      s!"|tailAfterDrain={u cd.tailAfterDrain}|ringAfterDrain={u cd.ringAfterDrain}" ++
      s!"|close2Len={cd.close2Len}|done=1")

    -- Destroy drains residual values and a parked waiter once; shell and node finalizers increment once.
    let _ ← sentinelReset
    let chanFinBefore ← testChanFinalizers
    let nodeFinBefore ← testNodeFinalizers
    let destroyed ← destroyScenario
    let sentAfterHelper ← sentinelFinalized
    let chanFinAfter ← testChanFinalizers
    let nodeFinAfter ← testNodeFinalizers
    say (s!"ns1|case=destroy|sentBeforeDestroy={u destroyed.sentBeforeDestroy}" ++
      s!"|sentAfterDestroy={u destroyed.sentAfterDestroy}" ++
      s!"|sentAfterSecondDestroy={u destroyed.sentAfterSecondDestroy}" ++
      s!"|sentAfterShell={u sentAfterHelper}" ++
      s!"|chanDestroyed={u destroyed.chanDestroyed}|chanClosed={u destroyed.chanClosed}" ++
      s!"|chanSize={u destroyed.chanSize}|chanHead={u destroyed.chanHead}" ++
      s!"|chanTail={u destroyed.chanTail}|chanRing={u destroyed.chanRing}" ++
      s!"|chanSenders={u destroyed.chanSenders}|chanReceivers={u destroyed.chanReceivers}" ++
      s!"|nodeState={u destroyed.nodeState}|nodeLinked={u destroyed.nodeLinked}" ++
      s!"|nodeHasWaiter={u destroyed.nodeHasWaiter}|nodeListKind={u destroyed.nodeListKind}" ++
      s!"|chanFinalizersBefore={u chanFinBefore}|chanFinalizersAfter={u chanFinAfter}" ++
      s!"|nodeFinalizersBefore={u nodeFinBefore}|nodeFinalizersAfter={u nodeFinAfter}|done=1")

    -- Shell finalizer alone releases residual buffered references once and increments its probe count once.
    let _ ← sentinelReset
    let shellChanFinBefore ← testChanFinalizers
    shellOnlyScenario
    let shellChanFinAfter ← testChanFinalizers
    let shellSentAfter ← sentinelFinalized
    say (s!"ns1|case=shellFinalizer|chanFinalizersBefore={u shellChanFinBefore}" ++
      s!"|chanFinalizersAfter={u shellChanFinAfter}" ++
      s!"|sentinelFinalizedAfter={u shellSentAfter}|done=1")

    return 0
  catch err =>
    IO.eprintln s!"native-sync NS1 setup failure: {err}"
    return 2

end NativeSyncNs1

public def main : IO UInt32 := NativeSyncNs1.main
