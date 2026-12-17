module

import Std
import fixture
import LeanIn

open NativeSyncFixture

/-!
# NS2 — native waiter node lifecycle and public channel route settlement

The first group of phases drives the exported node and channel C ABI directly with the read-only
`-DNATIVE_SYNC_TEST` probes. The second group drives public `Task.Sync.Channel` operations on synchronized
in-process fixtures: public contexts, recording push routes, executor owner-stop capabilities and one-shot
gates. No private Lean binding or field is read, and no external service, clock or network is reached.
-/

namespace NativeSyncNs2

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def u8 (x : UInt8) : String := toString x.toNat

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

private def waiterListSummary (ws : List Waiter) : IO String := do
  let mut parts : List String := []
  for w in ws do
    let tag ← sentinelTag w
    let mt ← sentinelIsMt w
    parts := parts ++ [s!"{tag.toNat}:{mt.toNat}"]
  pure (String.intercalate "," parts)

private def attachWaiter (c : ChanCore) (node : WaitNode) (tag : UInt64) :
    IO (UInt64 × UInt64 × UInt64) := do
  let w ← sentinelNew tag
  let mtBefore ← sentinelIsMt w
  let holder ← IO.mkRef (some w)
  let wPass ← match ← holder.get with
    | some x => pure x
    | none => throw (IO.userError "attach setup: missing waiter")
  let attached ← chanAttachNode c node wPass
  let mtAfter ← match ← holder.get with
    | some x => sentinelIsMt x
    | none => pure 0
  holder.set none
  pure (UInt64.ofNat attached.toNat, mtBefore, mtAfter)

private def sendSentinelBorrowed (c : ChanCore) (tag : UInt64) : IO String := do
  let s ← sentinelNew tag
  let r ← chanTrySend c s
  pure (sendText r)

-- Node basics and cancel-before-park/attach refusals ------------------------------------------------

private def phaseNodeBasics : IO Unit := do
  let runClassReady ← testChanClassReady
  let nodeClassReady ← testNodeClassReady
  let nodeA ← nodeNew
  let nodeMt ← testIsMt nodeA
  let nodeState ← testNodeState nodeA
  let nodeHasWaiter ← testNodeHasWaiter nodeA
  let nodeLinked ← testNodeLinked nodeA
  let nodeListKind ← testNodeListKind nodeA
  let cancelInitial ← chanNew 1
  let cancelPrepNode ← nodeNew
  let cancelPrep ← chanCancelNode cancelInitial cancelPrepNode
  let cancelPrepKind := match cancelPrep with
    | none => "none"
    | some _ => "some"
  let stateAfterCancelPrep ← testNodeState cancelPrepNode
  let hasWaiterAfterCancelPrep ← testNodeHasWaiter cancelPrepNode
  let _ ← sentinelReset
  let (refusedRes, refusedMtBefore, refusedMtAfter) ← attachWaiter cancelInitial cancelPrepNode 2002
  let finAfterRefusedAttach ← sentinelFinalized
  let stateAfterRefusedAttach ← testNodeState cancelPrepNode
  let hasWaiterAfterRefusedAttach ← testNodeHasWaiter cancelPrepNode
  chanLock cancelInitial
  let parkCanceledSend ← chanParkSendLocked cancelInitial cancelPrepNode
  chanUnlock cancelInitial
  let stateAfterParkRefuse ← testNodeState cancelPrepNode
  let linkedAfterParkRefuse ← testNodeLinked cancelPrepNode
  let sendersAfterParkRefuse ← testChanSenders cancelInitial
  let cancelRecvNode ← nodeNew
  let _ ← chanCancelNode cancelInitial cancelRecvNode
  chanLock cancelInitial
  let parkCanceledRecv ← chanParkRecvLocked cancelInitial cancelRecvNode
  chanUnlock cancelInitial
  let receiversAfterParkRefuse ← testChanReceivers cancelInitial
  let doneNode ← nodeNew
  nodeDestroy doneNode
  let stateDone ← testNodeState doneNode
  let cancelDone ← chanCancelNode cancelInitial doneNode
  let cancelDoneKind := match cancelDone with
    | none => "none"
    | some _ => "some"
  let stateAfterCancelDone ← testNodeState doneNode
  -- Attach accepted on PREPARING, then node destroy drops the attached descriptor once.
  let chA ← chanNew 1
  let attachNode ← nodeNew
  let _ ← sentinelReset
  let (attachRes, attachMtBefore, attachMtAfter) ← attachWaiter chA attachNode 2001
  let finAfterAttach ← sentinelFinalized
  let stateAfterAttach ← testNodeState attachNode
  let hasWaiterAfterAttach ← testNodeHasWaiter attachNode
  let linkedAfterAttach ← testNodeLinked attachNode
  nodeDestroy attachNode
  let finAfterDestroy ← sentinelFinalized
  let stateAfterDestroy ← testNodeState attachNode
  let hasWaiterAfterDestroy ← testNodeHasWaiter attachNode
  nodeDestroy attachNode
  let finAfterSecondDestroy ← sentinelFinalized
  say (s!"ns2|case=nodeBasics|chanClassReady={u runClassReady}|nodeClassReady={u nodeClassReady}" ++
    s!"|nodeMt={u nodeMt}|nodeState={u nodeState}|nodeHasWaiter={u nodeHasWaiter}" ++
    s!"|nodeLinked={u nodeLinked}|nodeListKind={u nodeListKind}" ++
    s!"|cancelPrepKind={cancelPrepKind}|stateAfterCancelPrep={u stateAfterCancelPrep}" ++
    s!"|hasWaiterAfterCancelPrep={u hasWaiterAfterCancelPrep}" ++
    s!"|refusedAttachRes={u refusedRes}|refusedMtBefore={u refusedMtBefore}" ++
    s!"|refusedMtAfter={u refusedMtAfter}|finAfterRefusedAttach={u finAfterRefusedAttach}" ++
    s!"|stateAfterRefusedAttach={u stateAfterRefusedAttach}" ++
    s!"|hasWaiterAfterRefusedAttach={u hasWaiterAfterRefusedAttach}" ++
    s!"|parkCanceledSend={u8 parkCanceledSend}|stateAfterParkRefuse={u stateAfterParkRefuse}" ++
    s!"|linkedAfterParkRefuse={u linkedAfterParkRefuse}" ++
    s!"|sendersAfterParkRefuse={u sendersAfterParkRefuse}" ++
    s!"|parkCanceledRecv={u8 parkCanceledRecv}" ++
    s!"|receiversAfterParkRefuse={u receiversAfterParkRefuse}" ++
    s!"|stateDone={u stateDone}|cancelDoneKind={cancelDoneKind}" ++
    s!"|stateAfterCancelDone={u stateAfterCancelDone}" ++
    s!"|attachRes={u attachRes}|attachMtBefore={u attachMtBefore}" ++
    s!"|attachMtAfter={u attachMtAfter}|finAfterAttach={u finAfterAttach}" ++
    s!"|stateAfterAttach={u stateAfterAttach}" ++
    s!"|hasWaiterAfterAttach={u hasWaiterAfterAttach}" ++
    s!"|linkedAfterAttach={u linkedAfterAttach}|finAfterDestroy={u finAfterDestroy}" ++
    s!"|stateAfterDestroy={u stateAfterDestroy}" ++
    s!"|hasWaiterAfterDestroy={u hasWaiterAfterDestroy}" ++
    s!"|finAfterSecondDestroy={u finAfterSecondDestroy}|done=1")

-- Park, cancel-parked, detach-to-taken cancel no-op ------------------------------------------------

private def phaseParkCancel : IO Unit := do
  let _ ← sentinelReset
  let chS ← chanNew 1
  let nodeS ← nodeNew
  let (attachS, mbS, maS) ← attachWaiter chS nodeS 3001
  chanLock chS
  let parkS ← chanParkSendLocked chS nodeS
  chanUnlock chS
  let sState ← testNodeState nodeS
  let sLinked ← testNodeLinked nodeS
  let sKind ← testNodeListKind nodeS
  let sHasWaiter ← testNodeHasWaiter nodeS
  let sSenders ← testChanSenders chS
  let sReceivers ← testChanReceivers chS
  let chR ← chanNew 1
  let nodeR ← nodeNew
  let (attachR, mbR, maR) ← attachWaiter chR nodeR 3002
  chanLock chR
  let parkR ← chanParkRecvLocked chR nodeR
  chanUnlock chR
  let rState ← testNodeState nodeR
  let rLinked ← testNodeLinked nodeR
  let rKind ← testNodeListKind nodeR
  let rHasWaiter ← testNodeHasWaiter nodeR
  let rSenders ← testChanSenders chR
  let rReceivers ← testChanReceivers chR
  let finBeforeCancel ← sentinelFinalized
  let removedRef ← IO.mkRef (none : Option Waiter)
  let removed ← chanCancelNode chS nodeS
  let (removedKind, removedTag, removedMt, finWhileHeld) ← match removed with
    | none => pure ("none", 0, 0, ← sentinelFinalized)
    | some w => do
        let tag ← sentinelTag w
        let mt ← sentinelIsMt w
        removedRef.set (some w)
        let fin ← sentinelFinalized
        pure ("some", tag, mt, fin)
  let stateCanceledS ← testNodeState nodeS
  let linkedCanceledS ← testNodeLinked nodeS
  let kindCanceledS ← testNodeListKind nodeS
  let hasWaiterCanceledS ← testNodeHasWaiter nodeS
  let sendersAfterCancel ← testChanSenders chS
  let second ← chanCancelNode chS nodeS
  let secondKind := match second with
    | none => "none"
    | some _ => "some"
  let finAfterSecond ← sentinelFinalized
  removedRef.set none
  let finAfterDrop ← sentinelFinalized
  -- Clean up the still-parked receiver node.
  let _ ← chanCancelNode chR nodeR
  say (s!"ns2|case=parkCancel|attachS={u attachS}|mtBeforeS={u mbS}|mtAfterS={u maS}" ++
    s!"|parkS={u8 parkS}|sState={u sState}|sLinked={u sLinked}|sKind={u sKind}" ++
    s!"|sHasWaiter={u sHasWaiter}|sSenders={u sSenders}|sReceivers={u sReceivers}" ++
    s!"|attachR={u attachR}|mtBeforeR={u mbR}|mtAfterR={u maR}|parkR={u8 parkR}" ++
    s!"|rState={u rState}|rLinked={u rLinked}|rKind={u rKind}|rHasWaiter={u rHasWaiter}" ++
    s!"|rSenders={u rSenders}|rReceivers={u rReceivers}" ++
    s!"|finBeforeCancel={u finBeforeCancel}|removedKind={removedKind}" ++
    s!"|removedTag={u removedTag}|removedMt={u removedMt}|finWhileHeld={u finWhileHeld}" ++
    s!"|stateCanceledS={u stateCanceledS}|linkedCanceledS={u linkedCanceledS}" ++
    s!"|kindCanceledS={u kindCanceledS}|hasWaiterCanceledS={u hasWaiterCanceledS}" ++
    s!"|sendersAfterCancel={u sendersAfterCancel}|secondKind={secondKind}" ++
    s!"|finAfterSecond={u finAfterSecond}|finAfterDrop={u finAfterDrop}|done=1")

private structure TakenObs where
  valueText : String
  wsSummary : String
  wsLen : Nat
  stateDetached : UInt64
  linkedDetached : UInt64
  hasWaiterDetached : UInt64
  sendersDetached : UInt64
  cancelKind : String
  stateAfterCancel : UInt64
  finBeforeCancel : UInt64
  finAfterCancel : UInt64
  stateAfterNodeDestroy : UInt64
  finAfterNodeDestroy : UInt64
  wsStillHeld : Nat
  finWhileHeld : UInt64

private def takenObs : IO TakenObs := do
  let ch ← chanNew 1
  let seed := sendText (← chanTrySend ch 5)
  if seed != "sentNoWake" then
    throw (IO.userError s!"taken setup: seed send returned {seed}")
  let node ← nodeNew
  let (attached, _, _) ← attachWaiter ch node 3003
  if attached != 1 then
    throw (IO.userError s!"taken setup: attach returned {attached}")
  chanLock ch
  let parked ← chanParkSendLocked ch node
  chanUnlock ch
  if parked != 0 then
    throw (IO.userError s!"taken setup: park returned {parked}")
  let recvRes ← chanTryRecv (α := Nat) ch
  match recvRes with
  | .valueWake v ws =>
      let wsRef ← IO.mkRef ws
      let wsCopy ← wsRef.get
      let wsText ← waiterListSummary wsCopy
      let wsLen := wsCopy.length
      let stateDetached ← testNodeState node
      let linkedDetached ← testNodeLinked node
      let hasWaiterDetached ← testNodeHasWaiter node
      let sendersDetached ← testChanSenders ch
      let finBeforeCancel ← sentinelFinalized
      let removed ← chanCancelNode ch node
      let cancelKind ← match removed with
        | none => pure "none"
        | some w => do
            let tag ← sentinelTag w
            pure s!"some:{tag.toNat}"
      let stateAfterCancel ← testNodeState node
      let finAfterCancel ← sentinelFinalized
      nodeDestroy node
      let stateAfterNodeDestroy ← testNodeState node
      let finAfterNodeDestroy ← sentinelFinalized
      let finWhileHeld ← sentinelFinalized
      let still ← wsRef.get
      let wsStillHeld := still.length
      pure { valueText := toString v, wsSummary := wsText, wsLen := wsLen,
             stateDetached := stateDetached, linkedDetached := linkedDetached,
             hasWaiterDetached := hasWaiterDetached, sendersDetached := sendersDetached,
             cancelKind := cancelKind, stateAfterCancel := stateAfterCancel,
             finBeforeCancel := finBeforeCancel, finAfterCancel := finAfterCancel,
             stateAfterNodeDestroy := stateAfterNodeDestroy,
             finAfterNodeDestroy := finAfterNodeDestroy, wsStillHeld := wsStillHeld,
             finWhileHeld := finWhileHeld }
  | _ => throw (IO.userError "taken setup: tryRecv did not return valueWake")

private def phaseTaken : IO Unit := do
  let _ ← sentinelReset
  let obs ← takenObs
  let finAfterDrop ← sentinelFinalized
  say (s!"ns2|case=taken|valueText={obs.valueText}|wsSummary={obs.wsSummary}" ++
    s!"|wsLen={obs.wsLen}|stateDetached={u obs.stateDetached}" ++
    s!"|linkedDetached={u obs.linkedDetached}|hasWaiterDetached={u obs.hasWaiterDetached}" ++
    s!"|sendersDetached={u obs.sendersDetached}|cancelKind={obs.cancelKind}" ++
    s!"|stateAfterCancel={u obs.stateAfterCancel}|finBeforeCancel={u obs.finBeforeCancel}" ++
    s!"|finAfterCancel={u obs.finAfterCancel}" ++
    s!"|stateAfterNodeDestroy={u obs.stateAfterNodeDestroy}" ++
    s!"|finAfterNodeDestroy={u obs.finAfterNodeDestroy}" ++
    s!"|wsStillHeld={obs.wsStillHeld}|finWhileHeld={u obs.finWhileHeld}" ++
    s!"|finAfterDrop={u finAfterDrop}|done=1")

-- node_destroy in each phase ------------------------------------------------------------------------

private def phaseNodeDestroy : IO Unit := do
  -- PREPARING with an attached waiter.
  let _ ← sentinelReset
  let chP ← chanNew 1
  let nodeP ← nodeNew
  let (attachP, _, _) ← attachWaiter chP nodeP 4001
  nodeDestroy nodeP
  let prepState ← testNodeState nodeP
  let prepLinked ← testNodeLinked nodeP
  let prepHasWaiter ← testNodeHasWaiter nodeP
  let prepFin ← sentinelFinalized
  nodeDestroy nodeP
  let prepFinSecond ← sentinelFinalized
  say (s!"ns2|case=nodeDestroyPrep|attach={u attachP}|state={u prepState}" ++
    s!"|linked={u prepLinked}|hasWaiter={u prepHasWaiter}|finAfter={u prepFin}" ++
    s!"|finAfterSecond={u prepFinSecond}|done=1")

  -- CANCELLED with a refused attach: the attach already dropped its waiter; destroy drops nothing.
  let _ ← sentinelReset
  let chC ← chanNew 1
  let nodeC ← nodeNew
  let _ ← chanCancelNode chC nodeC
  let (refused, _, _) ← attachWaiter chC nodeC 4002
  let finAfterRefused ← sentinelFinalized
  nodeDestroy nodeC
  let cancelState ← testNodeState nodeC
  let cancelLinked ← testNodeLinked nodeC
  let cancelHasWaiter ← testNodeHasWaiter nodeC
  let finAfterDestroy ← sentinelFinalized
  nodeDestroy nodeC
  let finAfterSecond ← sentinelFinalized
  say (s!"ns2|case=nodeDestroyCancelled|refused={u refused}|finAfterRefused={u finAfterRefused}" ++
    s!"|state={u cancelState}|linked={u cancelLinked}|hasWaiter={u cancelHasWaiter}" ++
    s!"|finAfter={u finAfterDestroy}|finAfterSecond={u finAfterSecond}|done=1")

  -- PARKED: destroy unlinks, drops the waiter once, releases the link reference and is idempotent.
  let _ ← sentinelReset
  let chK ← chanNew 1
  let nodeK ← nodeNew
  let (attachK, _, _) ← attachWaiter chK nodeK 4003
  chanLock chK
  let parkK ← chanParkSendLocked chK nodeK
  chanUnlock chK
  let linkedBefore ← testNodeLinked nodeK
  let sendersBefore ← testChanSenders chK
  nodeDestroy nodeK
  let parkedState ← testNodeState nodeK
  let parkedLinked ← testNodeLinked nodeK
  let parkedHasWaiter ← testNodeHasWaiter nodeK
  let sendersAfter ← testChanSenders chK
  let parkedFin ← sentinelFinalized
  nodeDestroy nodeK
  let parkedFinSecond ← sentinelFinalized
  say (s!"ns2|case=nodeDestroyParked|attach={u attachK}|park={u8 parkK}" ++
    s!"|linkedBefore={u linkedBefore}|sendersBefore={u sendersBefore}" ++
    s!"|state={u parkedState}|linked={u parkedLinked}|hasWaiter={u parkedHasWaiter}" ++
    s!"|sendersAfter={u sendersAfter}|finAfter={u parkedFin}" ++
    s!"|finAfterSecond={u parkedFinSecond}|done=1")

  -- DONE: a repeated destroy leaves the state and reference counts unchanged.
  let _ ← sentinelReset
  let nodeD ← nodeNew
  nodeDestroy nodeD
  let doneState ← testNodeState nodeD
  let doneLinked ← testNodeLinked nodeD
  let doneHasWaiter ← testNodeHasWaiter nodeD
  let doneFin ← sentinelFinalized
  nodeDestroy nodeD
  let doneStateSecond ← testNodeState nodeD
  let doneFinSecond ← sentinelFinalized
  say (s!"ns2|case=nodeDestroyDone|state={u doneState}|linked={u doneLinked}" ++
    s!"|hasWaiter={u doneHasWaiter}|finAfter={u doneFin}" ++
    s!"|stateSecond={u doneStateSecond}|finAfterSecond={u doneFinSecond}|done=1")

-- A linked node holds one counted shell reference -----------------------------------------------

private def parkLinkedOnly (tag : UInt64) : IO ChanCore := do
  let ch ← chanNew 1
  let node ← nodeNew
  let (attached, _, _) ← attachWaiter ch node tag
  if attached != 1 then
    throw (IO.userError s!"linked shell setup: attach returned {attached}")
  chanLock ch
  let parked ← chanParkSendLocked ch node
  chanUnlock ch
  if parked != 0 then
    throw (IO.userError s!"linked shell setup: park returned {parked}")
  pure ch

private def closeSummarize (ch : ChanCore) : IO (Nat × String) := do
  let batch ← chanClose ch
  let summary ← waiterListSummary batch
  let len := batch.length
  pure (len, summary)

private def phaseLinkedShell : IO Unit := do
  let _ ← sentinelReset
  let nodeFinBefore ← testNodeFinalizers
  let ch ← parkLinkedOnly 4101
  let nodeFinAfterPark ← testNodeFinalizers
  let sentAfterPark ← sentinelFinalized
  let nodeFinBeforeClose ← testNodeFinalizers
  let (batchLen, batchSummary) ← closeSummarize ch
  let nodeFinAfterClose ← testNodeFinalizers
  let sentAfterBatchDrop ← sentinelFinalized
  let closedProbe ← testChanClosed ch
  say (s!"ns2|case=linkedShell|nodeFinBefore={u nodeFinBefore}" ++
    s!"|nodeFinAfterPark={u nodeFinAfterPark}|sentAfterPark={u sentAfterPark}" ++
    s!"|nodeFinBeforeClose={u nodeFinBeforeClose}|batchLen={batchLen}" ++
    s!"|batchSummary={batchSummary}|nodeFinAfterClose={u nodeFinAfterClose}" ++
    s!"|sentAfterBatchDrop={u sentAfterBatchDrop}|closedProbe={u closedProbe}|done=1")

-- Close detaches both waiter lists into one caller-owned batch and buffered values drain ----------

private structure CloseBatchObs where
  sendersBefore : UInt64
  receiversBefore : UInt64
  batchLen : Nat
  batchSummary : String
  closedAfter : UInt64
  sendersAfter : UInt64
  receiversAfter : UInt64
  sState : UInt64
  sLinked : UInt64
  sHasWaiter : UInt64
  sKind : UInt64
  rState : UInt64
  rLinked : UInt64
  rHasWaiter : UInt64
  rKind : UInt64
  secondLen : Nat
  drain1 : String
  drain2 : String
  drain3 : String
  lateSend : String
  finWhileHeld : UInt64
  batchStillHeld : Nat

private def closeBatchObs : IO CloseBatchObs := do
  let ch ← chanNew 2
  let s1 := sendText (← chanTrySend ch 11)
  let s2 := sendText (← chanTrySend ch 22)
  if s1 != "sentNoWake" || s2 != "sentNoWake" then
    throw (IO.userError s!"close batch setup: seed sends returned {s1}/{s2}")
  let nodeS ← nodeNew
  let (a1, _, _) ← attachWaiter ch nodeS 5001
  let nodeR ← nodeNew
  let (a2, _, _) ← attachWaiter ch nodeR 5002
  if a1 != 1 || a2 != 1 then
    throw (IO.userError "close batch setup: attach was refused")
  chanLock ch
  let p1 ← chanParkSendLocked ch nodeS
  let p2 ← chanParkRecvLocked ch nodeR
  chanUnlock ch
  if p1 != 0 || p2 != 0 then
    throw (IO.userError "close batch setup: park was refused")
  let sendersBefore ← testChanSenders ch
  let receiversBefore ← testChanReceivers ch
  let batch ← chanClose ch
  let batchRef ← IO.mkRef batch
  let batchCopy ← batchRef.get
  let batchLen := batchCopy.length
  let batchSummary ← waiterListSummary batchCopy
  let closedAfter ← testChanClosed ch
  let sendersAfter ← testChanSenders ch
  let receiversAfter ← testChanReceivers ch
  let sState ← testNodeState nodeS
  let sLinked ← testNodeLinked nodeS
  let sHasWaiter ← testNodeHasWaiter nodeS
  let sKind ← testNodeListKind nodeS
  let rState ← testNodeState nodeR
  let rLinked ← testNodeLinked nodeR
  let rHasWaiter ← testNodeHasWaiter nodeR
  let rKind ← testNodeListKind nodeR
  let second ← chanClose ch
  let secondLen := second.length
  let drain1 ← recvNatText ch
  let drain2 ← recvNatText ch
  let drain3 ← recvNatText ch
  let lateSend := sendText (← chanTrySend ch 33)
  let finWhileHeld ← sentinelFinalized
  let still ← batchRef.get
  let batchStillHeld := still.length
  pure { sendersBefore := sendersBefore, receiversBefore := receiversBefore,
         batchLen := batchLen, batchSummary := batchSummary, closedAfter := closedAfter,
         sendersAfter := sendersAfter, receiversAfter := receiversAfter,
         sState := sState, sLinked := sLinked, sHasWaiter := sHasWaiter, sKind := sKind,
         rState := rState, rLinked := rLinked, rHasWaiter := rHasWaiter, rKind := rKind,
         secondLen := secondLen, drain1 := drain1, drain2 := drain2, drain3 := drain3,
         lateSend := lateSend, finWhileHeld := finWhileHeld, batchStillHeld := batchStillHeld }

private def phaseCloseBatch : IO Unit := do
  let _ ← sentinelReset
  let obs ← closeBatchObs
  let finAfterDrop ← sentinelFinalized
  say (s!"ns2|case=closeBatch|sendersBefore={u obs.sendersBefore}" ++
    s!"|receiversBefore={u obs.receiversBefore}|batchLen={obs.batchLen}" ++
    s!"|batchSummary={obs.batchSummary}|closedAfter={u obs.closedAfter}" ++
    s!"|sendersAfter={u obs.sendersAfter}|receiversAfter={u obs.receiversAfter}" ++
    s!"|sState={u obs.sState}|sLinked={u obs.sLinked}|sHasWaiter={u obs.sHasWaiter}" ++
    s!"|sKind={u obs.sKind}|rState={u obs.rState}|rLinked={u obs.rLinked}" ++
    s!"|rHasWaiter={u obs.rHasWaiter}|rKind={u obs.rKind}|secondLen={obs.secondLen}" ++
    s!"|drain1={obs.drain1}|drain2={obs.drain2}|drain3={obs.drain3}" ++
    s!"|lateSend={obs.lateSend}|finWhileHeld={u obs.finWhileHeld}" ++
    s!"|batchStillHeld={obs.batchStillHeld}|finAfterDrop={u finAfterDrop}|done=1")

-- chan_destroy unlinks linked nodes and releases each waiter once ---------------------------------

private structure ChanDestroyObs where
  finAfterDestroy : UInt64
  finAfterSecond : UInt64
  destroyed : UInt64
  closed : UInt64
  size : UInt64
  head : UInt64
  tail : UInt64
  ring : UInt64
  senders : UInt64
  receivers : UInt64
  sState : UInt64
  sLinked : UInt64
  sHasWaiter : UInt64
  sKind : UInt64
  rState : UInt64
  rLinked : UInt64
  rHasWaiter : UInt64
  rKind : UInt64

private def chanDestroyObs : IO ChanDestroyObs := do
  let ch ← chanNew 2
  let sentVal ← sendSentinelBorrowed ch 6000
  if sentVal != "sentNoWake" then
    throw (IO.userError s!"chan destroy setup: sentinel send returned {sentVal}")
  let nodeS ← nodeNew
  let (a1, _, _) ← attachWaiter ch nodeS 6001
  let nodeR ← nodeNew
  let (a2, _, _) ← attachWaiter ch nodeR 6002
  if a1 != 1 || a2 != 1 then
    throw (IO.userError "chan destroy setup: attach was refused")
  chanLock ch
  let p1 ← chanParkSendLocked ch nodeS
  let p2 ← chanParkRecvLocked ch nodeR
  chanUnlock ch
  if p1 != 0 || p2 != 0 then
    throw (IO.userError "chan destroy setup: park was refused")
  chanDestroy ch
  let finAfterDestroy ← sentinelFinalized
  let destroyed ← testChanDestroyed ch
  let closed ← testChanClosed ch
  let size ← testChanSize ch
  let head ← testChanHead ch
  let tail ← testChanTail ch
  let ring ← testChanRingCap ch
  let senders ← testChanSenders ch
  let receivers ← testChanReceivers ch
  let sState ← testNodeState nodeS
  let sLinked ← testNodeLinked nodeS
  let sHasWaiter ← testNodeHasWaiter nodeS
  let sKind ← testNodeListKind nodeS
  let rState ← testNodeState nodeR
  let rLinked ← testNodeLinked nodeR
  let rHasWaiter ← testNodeHasWaiter nodeR
  let rKind ← testNodeListKind nodeR
  chanDestroy ch
  let finAfterSecond ← sentinelFinalized
  pure { finAfterDestroy := finAfterDestroy, finAfterSecond := finAfterSecond,
         destroyed := destroyed, closed := closed, size := size, head := head,
         tail := tail, ring := ring, senders := senders, receivers := receivers,
         sState := sState, sLinked := sLinked, sHasWaiter := sHasWaiter, sKind := sKind,
         rState := rState, rLinked := rLinked, rHasWaiter := rHasWaiter, rKind := rKind }

private def phaseChanDestroy : IO Unit := do
  let _ ← sentinelReset
  let obs ← chanDestroyObs
  let finAfterHelper ← sentinelFinalized
  say (s!"ns2|case=chanDestroy|finAfterDestroy={u obs.finAfterDestroy}" ++
    s!"|finAfterSecond={u obs.finAfterSecond}|finAfterHelper={u finAfterHelper}" ++
    s!"|destroyed={u obs.destroyed}|closed={u obs.closed}|size={u obs.size}" ++
    s!"|head={u obs.head}|tail={u obs.tail}|ring={u obs.ring}" ++
    s!"|senders={u obs.senders}|receivers={u obs.receivers}" ++
    s!"|sState={u obs.sState}|sLinked={u obs.sLinked}|sHasWaiter={u obs.sHasWaiter}" ++
    s!"|sKind={u obs.sKind}|rState={u obs.rState}|rLinked={u obs.rLinked}" ++
    s!"|rHasWaiter={u obs.rHasWaiter}|rKind={u obs.rKind}|done=1")

-- Each operation detaches its own batch -----------------------------------------------------------

private structure BatchObs where
  resultKind : String
  valueText : String
  batchLen : Nat
  batchSummary : String
  sendersBefore : UInt64
  sendersAfter : UInt64
  receiversBefore : UInt64
  receiversAfter : UInt64
  state1 : UInt64
  state2 : UInt64
  linked1 : UInt64
  linked2 : UInt64
  hasWaiter1 : UInt64
  hasWaiter2 : UInt64
  finWhileHeld : UInt64
  batchStillHeld : Nat

private def senderBatchObs : IO BatchObs := do
  let ch ← chanNew 1
  let seed := sendText (← chanTrySend ch 5)
  if seed != "sentNoWake" then
    throw (IO.userError s!"sender batch setup: seed returned {seed}")
  let node1 ← nodeNew
  let (a1, _, _) ← attachWaiter ch node1 7001
  let node2 ← nodeNew
  let (a2, _, _) ← attachWaiter ch node2 7002
  if a1 != 1 || a2 != 1 then
    throw (IO.userError "sender batch setup: attach was refused")
  chanLock ch
  let p1 ← chanParkSendLocked ch node1
  let p2 ← chanParkSendLocked ch node2
  chanUnlock ch
  if p1 != 0 || p2 != 0 then
    throw (IO.userError "sender batch setup: park was refused")
  let sendersBefore ← testChanSenders ch
  let recvRes ← chanTryRecv (α := Nat) ch
  match recvRes with
  | .valueWake v ws =>
      let wsRef ← IO.mkRef ws
      let wsCopy ← wsRef.get
      let summary ← waiterListSummary wsCopy
      let len := wsCopy.length
      let sendersAfter ← testChanSenders ch
      let state1 ← testNodeState node1
      let state2 ← testNodeState node2
      let linked1 ← testNodeLinked node1
      let linked2 ← testNodeLinked node2
      let hasWaiter1 ← testNodeHasWaiter node1
      let hasWaiter2 ← testNodeHasWaiter node2
      let finWhileHeld ← sentinelFinalized
      let still ← wsRef.get
      let held := still.length
      pure { resultKind := "valueWake", valueText := toString v, batchLen := len,
             batchSummary := summary, sendersBefore := sendersBefore,
             sendersAfter := sendersAfter, receiversBefore := 0, receiversAfter := 0,
             state1 := state1, state2 := state2, linked1 := linked1, linked2 := linked2,
             hasWaiter1 := hasWaiter1, hasWaiter2 := hasWaiter2,
             finWhileHeld := finWhileHeld, batchStillHeld := held }
  | _ => throw (IO.userError "sender batch setup: tryRecv did not return valueWake")

private def receiverBatchObs : IO BatchObs := do
  let ch ← chanNew 1
  let node1 ← nodeNew
  let (a1, _, _) ← attachWaiter ch node1 7003
  let node2 ← nodeNew
  let (a2, _, _) ← attachWaiter ch node2 7004
  if a1 != 1 || a2 != 1 then
    throw (IO.userError "receiver batch setup: attach was refused")
  chanLock ch
  let p1 ← chanParkRecvLocked ch node1
  let p2 ← chanParkRecvLocked ch node2
  chanUnlock ch
  if p1 != 0 || p2 != 0 then
    throw (IO.userError "receiver batch setup: park was refused")
  let receiversBefore ← testChanReceivers ch
  let sendRes ← chanTrySend ch 9
  match sendRes with
  | .sentWake ws =>
      let wsRef ← IO.mkRef ws
      let wsCopy ← wsRef.get
      let summary ← waiterListSummary wsCopy
      let len := wsCopy.length
      let receiversAfter ← testChanReceivers ch
      let state1 ← testNodeState node1
      let state2 ← testNodeState node2
      let linked1 ← testNodeLinked node1
      let linked2 ← testNodeLinked node2
      let hasWaiter1 ← testNodeHasWaiter node1
      let hasWaiter2 ← testNodeHasWaiter node2
      let finWhileHeld ← sentinelFinalized
      let still ← wsRef.get
      let held := still.length
      pure { resultKind := "sentWake", valueText := "none", batchLen := len,
             batchSummary := summary, sendersBefore := 0, sendersAfter := 0,
             receiversBefore := receiversBefore, receiversAfter := receiversAfter,
             state1 := state1, state2 := state2, linked1 := linked1, linked2 := linked2,
             hasWaiter1 := hasWaiter1, hasWaiter2 := hasWaiter2,
             finWhileHeld := finWhileHeld, batchStillHeld := held }
  | _ => throw (IO.userError "receiver batch setup: trySend did not return sentWake")

private def phaseBatches : IO Unit := do
  let _ ← sentinelReset
  let sendObs ← senderBatchObs
  let sendFinAfterDrop ← sentinelFinalized
  say (s!"ns2|case=senderBatch|resultKind={sendObs.resultKind}|valueText={sendObs.valueText}" ++
    s!"|batchLen={sendObs.batchLen}|batchSummary={sendObs.batchSummary}" ++
    s!"|sendersBefore={u sendObs.sendersBefore}|sendersAfter={u sendObs.sendersAfter}" ++
    s!"|state1={u sendObs.state1}|state2={u sendObs.state2}" ++
    s!"|linked1={u sendObs.linked1}|linked2={u sendObs.linked2}" ++
    s!"|hasWaiter1={u sendObs.hasWaiter1}|hasWaiter2={u sendObs.hasWaiter2}" ++
    s!"|finWhileHeld={u sendObs.finWhileHeld}|batchStillHeld={sendObs.batchStillHeld}" ++
    s!"|finAfterDrop={u sendFinAfterDrop}|done=1")
  let _ ← sentinelReset
  let recvObs ← receiverBatchObs
  let recvFinAfterDrop ← sentinelFinalized
  say (s!"ns2|case=receiverBatch|resultKind={recvObs.resultKind}" ++
    s!"|batchLen={recvObs.batchLen}|batchSummary={recvObs.batchSummary}" ++
    s!"|receiversBefore={u recvObs.receiversBefore}" ++
    s!"|receiversAfter={u recvObs.receiversAfter}" ++
    s!"|state1={u recvObs.state1}|state2={u recvObs.state2}" ++
    s!"|linked1={u recvObs.linked1}|linked2={u recvObs.linked2}" ++
    s!"|hasWaiter1={u recvObs.hasWaiter1}|hasWaiter2={u recvObs.hasWaiter2}" ++
    s!"|finWhileHeld={u recvObs.finWhileHeld}|batchStillHeld={recvObs.batchStillHeld}" ++
    s!"|finAfterDrop={u recvFinAfterDrop}|done=1")

-- Locked readiness checks and closed/destroyed park refusals -------------------------------------

private def phaseReadiness : IO Unit := do
  let ch ← chanNew 1
  chanLock ch
  let sEmpty ← chanSendReadyLocked ch
  let rEmpty ← chanRecvReadyLocked ch
  chanUnlock ch
  let sendRes := sendText (← chanTrySend ch 5)
  chanLock ch
  let sFull ← chanSendReadyLocked ch
  let rValue ← chanRecvReadyLocked ch
  chanUnlock ch
  let recvValue ← recvNatText ch
  let _ ← chanClose ch
  chanLock ch
  let sClosed ← chanSendReadyLocked ch
  let rClosedEmpty ← chanRecvReadyLocked ch
  chanUnlock ch

  let ch2 ← chanNew 1
  let _ ← chanTrySend ch2 6
  let _ ← chanClose ch2
  chanLock ch2
  let rClosedValue ← chanRecvReadyLocked ch2
  chanUnlock ch2
  let recvBuffered ← recvNatText ch2
  chanLock ch2
  let rClosedAfterDrain ← chanRecvReadyLocked ch2
  chanUnlock ch2

  let chClosed ← chanNew 1
  let _ ← chanClose chClosed
  let nodeClosed ← nodeNew
  chanLock chClosed
  let parkClosedSend ← chanParkSendLocked chClosed nodeClosed
  let parkClosedRecv ← chanParkRecvLocked chClosed nodeClosed
  chanUnlock chClosed
  let nodeClosedState ← testNodeState nodeClosed
  let nodeClosedLinked ← testNodeLinked nodeClosed
  let closedSenders ← testChanSenders chClosed
  let closedReceivers ← testChanReceivers chClosed

  let chDestroyed ← chanNew 1
  chanDestroy chDestroyed
  let nodeDestroyed ← nodeNew
  chanLock chDestroyed
  let parkDestroyedSend ← chanParkSendLocked chDestroyed nodeDestroyed
  let parkDestroyedRecv ← chanParkRecvLocked chDestroyed nodeDestroyed
  chanUnlock chDestroyed
  let nodeDestroyedState ← testNodeState nodeDestroyed
  let nodeDestroyedLinked ← testNodeLinked nodeDestroyed

  say (s!"ns2|case=readiness|sendEmpty={u8 sEmpty}|recvEmpty={u8 rEmpty}" ++
    s!"|sendResult={sendRes}|sendFull={u8 sFull}|recvValue={u8 rValue}" ++
    s!"|recvGot={recvValue}|sendClosed={u8 sClosed}|recvClosedEmpty={u8 rClosedEmpty}" ++
    s!"|recvClosedValue={u8 rClosedValue}|recvBuffered={recvBuffered}" ++
    s!"|recvClosedAfterDrain={u8 rClosedAfterDrain}" ++
    s!"|parkClosedSend={u8 parkClosedSend}|parkClosedRecv={u8 parkClosedRecv}" ++
    s!"|nodeClosedState={u nodeClosedState}|nodeClosedLinked={u nodeClosedLinked}" ++
    s!"|closedSenders={u closedSenders}|closedReceivers={u closedReceivers}" ++
    s!"|parkDestroyedSend={u8 parkDestroyedSend}|parkDestroyedRecv={u8 parkDestroyedRecv}" ++
    s!"|nodeDestroyedState={u nodeDestroyedState}" ++
    s!"|nodeDestroyedLinked={u nodeDestroyedLinked}|done=1")

-- Public channel route controls and owner-stop settlement ----------------------------------------

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256
private abbrev Atomic := LeanIn.Task.Async
private abbrev Item := LeanIn.Task.Item
private abbrev Ctx := LeanIn.Task.Ctx
private abbrev Cancel := LeanIn.Task.Cancel
private abbrev Channel := LeanIn.Task.Sync.Channel String
private abbrev SendRes := LeanIn.Task.Sync.SendResult
private abbrev RecvRes := LeanIn.Task.Sync.RecvResult String

private def tidText (t : UInt64) : String := toString t.toNat

private def threadText : IO String := do return tidText (← IO.getTID)

private def listText (xs : List String) : String :=
  if xs.isEmpty then "none" else String.intercalate "," xs

private def pubSendText : SendRes → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def pubRecvText : RecvRes → String
  | .value v => "value:" ++ v
  | .empty => "empty"
  | .closed => "closed"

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

private structure Countdown where
  left : Std.Mutex Nat
  done : Event

private def Countdown.new (n : Nat) : IO Countdown := do
  return { left := ← Std.Mutex.new n, done := ← Event.new }

private def Countdown.one (c : Countdown) : IO Unit := do
  let last ← c.left.atomically do
    let v ← get
    set (v - 1)
    return v == 1
  if last then Event.signal c.done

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

private def lift {α : Type} (act : IO α) : Atomic α := LeanIn.Task.Async.ofIO act

private def laneText (ctx : Ctx) : String :=
  match ctx.currentOwnerLane? with
  | some (_, i) => toString i
  | none => "none"

private def observed {α : Type} (r : Rec) (key : String) (a : Atomic α) : Atomic α := do
  let t ← lift threadText
  let _ ← lift (r.put key t)
  a

private def actorItem {α : Type} (cancel : Cancel) (e : Ex) (a : Atomic α)
    (done : α → Ctx → IO Unit) : Item :=
  LeanIn.Task.Item.ofIndexed (some cancel) (fun i => LeanIn.Runtime.fired cancel e a done i)

private def actionItem (act : IO Unit) : Item := LeanIn.Task.Item.ofAction act

private def noPush : Item → BaseIO Unit := fun _ => pure ()

private def fireItems (xs : List Item) : IO Unit := do
  for it in xs do it.fire

private def recvDone (d : DoneLog) : RecvRes → Ctx → IO Unit :=
  fun r _ => d.add (pubRecvText r)

private def sendDone (d : DoneLog) : SendRes → Ctx → IO Unit :=
  fun r _ => d.add (pubSendText r)

private def phasePublicRoutes : IO Unit := do
  let dummy : Item → BaseIO Unit := noPush
  -- trySend wakes a parked receiver on the caller's supplied push.
  let chA ← LeanIn.Task.Sync.Channel.new String 1
  let waiterLogA ← RouteLog.new
  let wakerLogA ← RouteLog.new
  let doneA ← DoneLog.new
  let cancelA ← LeanIn.Task.Cancel.new
  let ctxA := LeanIn.Task.Ctx.unbound cancelA waiterLogA.push
  (LeanIn.Task.Sync.Channel.recv chA).step (recvDone doneA) ctxA
  let beforeA ← doneA.entries
  let sendResA ← LeanIn.Task.Sync.Channel.trySend chA "via-trySend" wakerLogA.push
  let afterA ← doneA.entries
  let waiterCountA ← waiterLogA.count
  let wakerCountA ← wakerLogA.count
  let wakerItemsA ← wakerLogA.take
  fireItems wakerItemsA
  let finalA ← doneA.entries

  -- tryRecv wakes a parked sender on the caller's supplied push.
  let chB ← LeanIn.Task.Sync.Channel.new String 1
  let _ ← LeanIn.Task.Sync.Channel.trySend chB "seed" dummy
  let waiterLogB ← RouteLog.new
  let wakerLogB ← RouteLog.new
  let doneB ← DoneLog.new
  let cancelB ← LeanIn.Task.Cancel.new
  let ctxB := LeanIn.Task.Ctx.unbound cancelB waiterLogB.push
  (LeanIn.Task.Sync.Channel.send chB "queued").step (sendDone doneB) ctxB
  let beforeB ← doneB.entries
  let recvResB ← LeanIn.Task.Sync.Channel.tryRecv chB wakerLogB.push
  let afterB ← doneB.entries
  let waiterCountB ← waiterLogB.count
  let wakerCountB ← wakerLogB.count
  let wakerItemsB ← wakerLogB.take
  fireItems wakerItemsB
  let finalB ← doneB.entries

  -- send wakes a parked receiver on the waking step's ctx.resume.
  let chC ← LeanIn.Task.Sync.Channel.new String 1
  let waiterLogC ← RouteLog.new
  let wakerLogC ← RouteLog.new
  let doneC ← DoneLog.new
  let cancelC ← LeanIn.Task.Cancel.new
  let ctxWaiterC := LeanIn.Task.Ctx.unbound cancelC waiterLogC.push
  (LeanIn.Task.Sync.Channel.recv chC).step (recvDone doneC) ctxWaiterC
  let wakerCancelC ← LeanIn.Task.Cancel.new
  let ctxWakerC := LeanIn.Task.Ctx.unbound wakerCancelC wakerLogC.push
  (LeanIn.Task.Sync.Channel.send chC "via-send").step (sendDone doneC) ctxWakerC
  let beforeC ← doneC.entries
  let waiterCountC ← waiterLogC.count
  let wakerCountC ← wakerLogC.count
  let wakerItemsC ← wakerLogC.take
  fireItems wakerItemsC
  let finalC ← doneC.entries

  -- recv wakes a parked sender on the waking step's ctx.resume.
  let chD ← LeanIn.Task.Sync.Channel.new String 1
  let _ ← LeanIn.Task.Sync.Channel.trySend chD "seedD" dummy
  let waiterLogD ← RouteLog.new
  let wakerLogD ← RouteLog.new
  let doneD ← DoneLog.new
  let cancelD ← LeanIn.Task.Cancel.new
  let ctxWaiterD := LeanIn.Task.Ctx.unbound cancelD waiterLogD.push
  (LeanIn.Task.Sync.Channel.send chD "queuedD").step (sendDone doneD) ctxWaiterD
  let wakerCancelD ← LeanIn.Task.Cancel.new
  let ctxWakerD := LeanIn.Task.Ctx.unbound wakerCancelD wakerLogD.push
  (LeanIn.Task.Sync.Channel.recv chD).step (recvDone doneD) ctxWakerD
  let beforeD ← doneD.entries
  let waiterCountD ← waiterLogD.count
  let wakerCountD ← wakerLogD.count
  let wakerItemsD ← wakerLogD.take
  fireItems wakerItemsD
  let finalD ← doneD.entries

  -- close wakes a parked receiver on the waiter's captured resumeShared.
  let chE ← LeanIn.Task.Sync.Channel.new String 1
  let waiterLogE ← RouteLog.new
  let closeLogE ← RouteLog.new
  let doneE ← DoneLog.new
  let cancelE ← LeanIn.Task.Cancel.new
  let ctxE : Ctx :=
    { (LeanIn.Task.Ctx.unbound cancelE waiterLogE.push) with
        resume := waiterLogE.push
        routeAt := fun _ => waiterLogE.push
        resumeShared := closeLogE.push }
  (LeanIn.Task.Sync.Channel.recv chE).step (recvDone doneE) ctxE
  LeanIn.Task.Sync.Channel.close chE
  let beforeE ← doneE.entries
  let waiterCountE ← waiterLogE.count
  let closeCountE ← closeLogE.count
  let closeItemsE ← closeLogE.take
  fireItems closeItemsE
  let finalE ← doneE.entries

  say (s!"ns2|case=publicRoutes|trySendResult={pubSendText sendResA}" ++
    s!"|trySendBefore={listText beforeA}|trySendAfter={listText afterA}" ++
    s!"|trySendRoute={wakerCountA}|trySendWaiterRoute={waiterCountA}" ++
    s!"|trySendDone={listText finalA}" ++
    s!"|tryRecvResult={pubRecvText recvResB}|tryRecvBefore={listText beforeB}" ++
    s!"|tryRecvAfter={listText afterB}|tryRecvRoute={wakerCountB}" ++
    s!"|tryRecvWaiterRoute={waiterCountB}|tryRecvDone={listText finalB}" ++
    s!"|sendBeforeFire={listText beforeC}|sendRoute={wakerCountC}" ++
    s!"|sendWaiterRoute={waiterCountC}|sendDone={listText finalC}" ++
    s!"|recvBeforeFire={listText beforeD}|recvRoute={wakerCountD}" ++
    s!"|recvWaiterRoute={waiterCountD}|recvDone={listText finalD}" ++
    s!"|closeBeforeFire={listText beforeE}|closeRoute={closeCountE}" ++
    s!"|closeWaiterRoute={waiterCountE}|closeDone={listText finalE}|done=1")

private def concurrentTrySendAction (r : Rec) (startGate releaseGate : Event) (ch : Channel)
    (wakerLog : RouteLog) : Atomic Unit := do
  let _ ← lift (Event.signal startGate)
  let _ ← lift (Event.wait releaseGate)
  let res ← lift (LeanIn.Task.Sync.Channel.trySend ch "viaA" wakerLog.push)
  let _ ← lift (r.put "concurrent.trySendResult" (pubSendText res))
  pure ()

private def concurrentTryRecvAction (r : Rec) (startGate releaseGate : Event) (ch : Channel)
    (wakerLog : RouteLog) : Atomic Unit := do
  let _ ← lift (Event.signal startGate)
  let _ ← lift (Event.wait releaseGate)
  let res ← lift (LeanIn.Task.Sync.Channel.tryRecv ch wakerLog.push)
  let _ ← lift (r.put "concurrent.tryRecvResult" (pubRecvText res))
  pure ()

private def phaseConcurrentRoutes : IO Unit := do
  let dummy : Item → BaseIO Unit := noPush
  let chA ← LeanIn.Task.Sync.Channel.new String 1
  let waiterLogA ← RouteLog.new
  let wakerLogA ← RouteLog.new
  let doneA ← DoneLog.new
  let cancelA ← LeanIn.Task.Cancel.new
  (LeanIn.Task.Sync.Channel.recv chA).step (recvDone doneA) (LeanIn.Task.Ctx.unbound cancelA waiterLogA.push)
  let chB ← LeanIn.Task.Sync.Channel.new String 1
  let seeded ← LeanIn.Task.Sync.Channel.trySend chB "seedB" dummy
  match seeded with
  | .sent => pure ()
  | _ => throw (IO.userError "concurrent route setup: channel B seed was not accepted")
  let waiterLogB ← RouteLog.new
  let wakerLogB ← RouteLog.new
  let doneB ← DoneLog.new
  let cancelB ← LeanIn.Task.Cancel.new
  (LeanIn.Task.Sync.Channel.send chB "queuedB").step (sendDone doneB)
    (LeanIn.Task.Ctx.unbound cancelB waiterLogB.push)
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  try
    let r ← Rec.new
    let startA ← Event.new
    let startB ← Event.new
    let releaseGate ← Event.new
    let doneEventA ← Event.new
    let doneEventB ← Event.new
    let cancelItemA ← LeanIn.Task.Cancel.new
    let cancelItemB ← LeanIn.Task.Cancel.new
    e.pushPinnedRaw 0 (actorItem cancelItemA e
      (concurrentTrySendAction r startA releaseGate chA wakerLogA)
      (fun _ _ => Event.signal doneEventA))
    e.pushPinnedRaw 1 (actorItem cancelItemB e
      (concurrentTryRecvAction r startB releaseGate chB wakerLogB)
      (fun _ _ => Event.signal doneEventB))
    Event.wait startA
    Event.wait startB
    Event.signal releaseGate
    Event.wait doneEventA
    Event.wait doneEventB
    let sendResult ← r.finding "concurrent.trySendResult"
    let recvResult ← r.finding "concurrent.tryRecvResult"
    let waiterCountA ← waiterLogA.count
    let wakerCountA ← wakerLogA.count
    let waiterCountB ← waiterLogB.count
    let wakerCountB ← wakerLogB.count
    let beforeA ← doneA.entries
    let beforeB ← doneB.entries
    let itemsA ← wakerLogA.take
    let itemsB ← wakerLogB.take
    fireItems itemsA
    fireItems itemsB
    let finalA ← doneA.entries
    let finalB ← doneB.entries
    say (s!"ns2|case=concurrentRoutes|trySendResult={sendResult}" ++
      s!"|tryRecvResult={recvResult}" ++
      s!"|trySendWaiterRoute={waiterCountA}|trySendWakerRoute={wakerCountA}" ++
      s!"|tryRecvWaiterRoute={waiterCountB}|tryRecvWakerRoute={wakerCountB}" ++
      s!"|trySendBefore={listText beforeA}|tryRecvBefore={listText beforeB}" ++
      s!"|trySendDone={listText finalA}|tryRecvDone={listText finalB}|done=1")
  finally
    carriers.stop
    carriers.join

private def phaseOwnerStop : IO Unit := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriersFrom e 1 1
  try
    let r ← Rec.new
    let pushShared := LeanIn.Runtime.sharedPush e

    -- Token cancellation on a parked receiver yields no settlement and leaves the channel usable.
    let chCancel ← LeanIn.Task.Sync.Channel.new String 1
    let cancelToken ← LeanIn.Task.Cancel.new
    let cancelCount ← Counter.new
    let cancelDone : RecvRes → Ctx → IO Unit := fun res _ => do
      cancelCount.inc
      r.put "cancel.doneResult" (pubRecvText res)
    let cancelBarrier ← Event.new
    e.pushPinnedRaw 1 (actorItem cancelToken e
      (observed r "cancel.ownerTid" (LeanIn.Task.Sync.Channel.recv chCancel)) cancelDone)
    e.pushPinnedRaw 1 (actionItem (Event.signal cancelBarrier))
    Event.wait cancelBarrier
    cancelToken.cancel
    let cancelDoneAfterCancel ← cancelCount.value
    let cancelBarrier2 ← Event.new
    e.pushPinnedRaw 1 (actionItem (Event.signal cancelBarrier2))
    Event.wait cancelBarrier2
    let cancelDoneAfterBarrier ← cancelCount.value
    let sendAfterCancel ← LeanIn.Task.Sync.Channel.trySend chCancel "after-cancel" pushShared
    let cancelBarrier3 ← Event.new
    e.pushPinnedRaw 1 (actionItem (Event.signal cancelBarrier3))
    Event.wait cancelBarrier3
    let cancelDoneAfterSend ← cancelCount.value
    let recvAfterCancel ← LeanIn.Task.Sync.Channel.tryRecv chCancel pushShared
    r.put "cancel.sendResult" (pubSendText sendAfterCancel)
    r.put "cancel.recvResult" (pubRecvText recvAfterCancel)

    -- One accepted retry and two owner-stop closed settlements on the same held worker.
    let chAccepted ← LeanIn.Task.Sync.Channel.new String 1
    let chClosedRecv ← LeanIn.Task.Sync.Channel.new String 1
    let chClosedSend ← LeanIn.Task.Sync.Channel.new String 1
    let dummy : Item → BaseIO Unit := noPush
    let seed ← LeanIn.Task.Sync.Channel.trySend chClosedSend "seed" dummy
    match seed with
    | .sent => pure ()
    | _ => throw (IO.userError "owner stop setup: closed-send seed was not accepted")
    let cancelAccepted ← LeanIn.Task.Cancel.new
    let cancelClosedRecv ← LeanIn.Task.Cancel.new
    let cancelClosedSend ← LeanIn.Task.Cancel.new
    let doneAccepted ← Counter.new
    let doneClosedRecv ← Counter.new
    let doneClosedSend ← Counter.new
    let waits ← Countdown.new 3
    let parkedBarrier ← Event.new
    let holdRelease ← Event.new
    let recvDoneRec (op : String) (counter : Counter) : RecvRes → Ctx → IO Unit :=
      fun res ctx => do
        counter.inc
        r.put (op ++ ".doneResult") (pubRecvText res)
        r.put (op ++ ".doneTid") (← threadText)
        r.put (op ++ ".doneLane") (laneText ctx)
        Countdown.one waits
    let sendDoneRec (op : String) (counter : Counter) : SendRes → Ctx → IO Unit :=
      fun res ctx => do
        counter.inc
        r.put (op ++ ".doneResult") (pubSendText res)
        r.put (op ++ ".doneTid") (← threadText)
        r.put (op ++ ".doneLane") (laneText ctx)
        Countdown.one waits
    e.pushPinnedRaw 1 (actorItem cancelAccepted e
      (observed r "accepted.ownerTid" (LeanIn.Task.Sync.Channel.recv chAccepted))
      (recvDoneRec "accepted" doneAccepted))
    e.pushPinnedRaw 1 (actorItem cancelClosedRecv e
      (observed r "closedRecv.ownerTid" (LeanIn.Task.Sync.Channel.recv chClosedRecv))
      (recvDoneRec "closedRecv" doneClosedRecv))
    e.pushPinnedRaw 1 (actorItem cancelClosedSend e
      (observed r "closedSend.ownerTid" (LeanIn.Task.Sync.Channel.send chClosedSend "blocked"))
      (sendDoneRec "closedSend" doneClosedSend))
    e.pushPinnedRaw 1 (actionItem (do
      Event.signal parkedBarrier
      Event.wait holdRelease))
    Event.wait parkedBarrier
    let sendAccepted ← LeanIn.Task.Sync.Channel.trySend chAccepted "accepted" pushShared
    r.put "accepted.sendResult" (pubSendText sendAccepted)
    e.stop
    Event.signal holdRelease
    Event.wait waits.done
    let acceptedCount ← doneAccepted.value
    let closedRecvCount ← doneClosedRecv.value
    let closedSendCount ← doneClosedSend.value
    say (s!"ns2|case=ownerStop|cancelOwnerTid={(← r.finding "cancel.ownerTid")}" ++
      s!"|cancelDoneAfterCancel={cancelDoneAfterCancel}" ++
      s!"|cancelDoneAfterBarrier={cancelDoneAfterBarrier}" ++
      s!"|cancelDoneAfterSend={cancelDoneAfterSend}" ++
      s!"|cancelSendResult={(← r.finding "cancel.sendResult")}" ++
      s!"|cancelRecvResult={(← r.finding "cancel.recvResult")}" ++
      s!"|acceptedOwnerTid={(← r.finding "accepted.ownerTid")}" ++
      s!"|acceptedDoneTid={(← r.finding "accepted.doneTid")}" ++
      s!"|acceptedDoneLane={(← r.finding "accepted.doneLane")}" ++
      s!"|acceptedDoneResult={(← r.finding "accepted.doneResult")}" ++
      s!"|acceptedSendResult={(← r.finding "accepted.sendResult")}" ++
      s!"|acceptedDoneCount={acceptedCount}" ++
      s!"|closedRecvOwnerTid={(← r.finding "closedRecv.ownerTid")}" ++
      s!"|closedRecvDoneTid={(← r.finding "closedRecv.doneTid")}" ++
      s!"|closedRecvDoneLane={(← r.finding "closedRecv.doneLane")}" ++
      s!"|closedRecvDoneResult={(← r.finding "closedRecv.doneResult")}" ++
      s!"|closedRecvDoneCount={closedRecvCount}" ++
      s!"|closedSendOwnerTid={(← r.finding "closedSend.ownerTid")}" ++
      s!"|closedSendDoneTid={(← r.finding "closedSend.doneTid")}" ++
      s!"|closedSendDoneLane={(← r.finding "closedSend.doneLane")}" ++
      s!"|closedSendDoneResult={(← r.finding "closedSend.doneResult")}" ++
      s!"|closedSendDoneCount={closedSendCount}|done=1")
  finally
    carriers.stop
    carriers.join

public def main : IO UInt32 := do
  try
    phaseNodeBasics
    phaseParkCancel
    phaseTaken
    phaseNodeDestroy
    phaseLinkedShell
    phaseCloseBatch
    phaseChanDestroy
    phaseBatches
    phaseReadiness
    phasePublicRoutes
    phaseConcurrentRoutes
    phaseOwnerStop
    return 0
  catch err =>
    IO.eprintln s!"native-sync NS2 setup failure: {err}"
    return 2

end NativeSyncNs2

public def main : IO UInt32 := NativeSyncNs2.main
