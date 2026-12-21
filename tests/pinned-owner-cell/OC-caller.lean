module

import LeanIn

/-! Temporary caller for tests/pinned-owner-cell-contract.sh. It imports `LeanIn` only, so the public
`LeanIn.Runtime.OwnerLaneCell` module and operations are reached through the public import, and calls the
temporary driver's counted payload, probe and worker helpers. It prints exactly one record line per invocation. -/

/-- A temporary opaque payload type standing in for a generic stored value. Its `Nonempty` instance is a proof
term: it is erased at code generation and is never a runtime argument. -/
opaque OcPayload : Type

axiom ocPayloadNonempty : Nonempty OcPayload

instance : Nonempty OcPayload := ocPayloadNonempty

@[extern "oc_payload_new"] opaque ocPayloadNew (tag : UInt64) : IO OcPayload
@[extern "oc_payload_tag"] opaque ocPayloadTag (p : @& OcPayload) : BaseIO UInt64
@[extern "oc_payload_is_mt"] opaque ocPayloadIsMt (p : @& OcPayload) : BaseIO UInt64
@[extern "oc_payload_rc"] opaque ocPayloadRc (p : @& OcPayload) : BaseIO UInt64
@[extern "oc_payload_drop"] opaque ocPayloadDrop (p : OcPayload) : BaseIO Unit
@[extern "oc_payload_finalizers"] opaque ocPayloadFinalizers : BaseIO UInt64
@[extern "oc_payload_reset"] opaque ocPayloadReset : BaseIO Unit

@[extern "oc_mark_shell_mt"] opaque ocMarkShellMt (r : @& IO.Ref OcPayload) : BaseIO Unit
@[extern "oc_is_mt_obj"] opaque ocIsMtObj (r : @& IO.Ref OcPayload) : BaseIO UInt64

@[extern "oc_drop_owner_cell"] opaque ocDropOwnerCell {α : Type}
  (cell : LeanIn.Runtime.OwnerLaneCell α) : BaseIO UInt64

@[extern "oc_worker_release_payload"] opaque ocWorkerReleasePayload (p : OcPayload) : BaseIO UInt64
@[extern "oc_worker_release_cell"] opaque ocWorkerReleaseCell {α : Type}
  (cell : LeanIn.Runtime.OwnerLaneCell α) : BaseIO UInt64

@[extern "oc1_native_run"] opaque oc1NativeRun : IO Unit
@[extern "oc1_native_get_tag"] opaque oc1NativeGetTag : BaseIO UInt64
@[extern "oc1_native_get_mt"] opaque oc1NativeGetMt : BaseIO UInt64
@[extern "oc1_native_get_rc"] opaque oc1NativeGetRc : BaseIO UInt64
@[extern "oc1_native_stored_rc_after_alias_drop"] opaque oc1NativeStoredRcAfterAliasDrop : BaseIO UInt64
@[extern "oc1_native_set_tag"] opaque oc1NativeSetTag : BaseIO UInt64
@[extern "oc1_native_set_finalized"] opaque oc1NativeSetFinalized : BaseIO UInt64
@[extern "oc1_native_swap_old_tag"] opaque oc1NativeSwapOldTag : BaseIO UInt64
@[extern "oc1_native_swap_old_rc"] opaque oc1NativeSwapOldRc : BaseIO UInt64
@[extern "oc1_native_swap_old_mt"] opaque oc1NativeSwapOldMt : BaseIO UInt64
@[extern "oc1_native_swap_finalized"] opaque oc1NativeSwapFinalized : BaseIO UInt64
@[extern "oc1_native_destroy_finalized"] opaque oc1NativeDestroyFinalized : BaseIO UInt64
@[extern "oc1_native_repeat_destroy_finalized"] opaque oc1NativeRepeatDestroyFinalized : BaseIO UInt64
@[extern "oc1_native_shell_after_destroy_finalized"] opaque oc1NativeShellAfterDestroyFinalized : BaseIO UInt64
@[extern "oc1_native_literal_shell_before"] opaque oc1NativeLiteralShellBefore : BaseIO UInt64
@[extern "oc1_native_literal_shell_after"] opaque oc1NativeLiteralShellAfter : BaseIO UInt64

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def ptag (p : @& OcPayload) : BaseIO Nat := do
  let tag ← ocPayloadTag p
  pure tag.toNat

private def pmt (p : @& OcPayload) : BaseIO Nat := do
  let bit ← ocPayloadIsMt p
  pure bit.toNat

private def prc (p : @& OcPayload) : BaseIO Nat := do
  let rc ← ocPayloadRc p
  pure rc.toNat

private def finalizers : BaseIO Nat := do
  let n ← ocPayloadFinalizers
  pure n.toNat

private def dropCellCount {α : Type} (cell : LeanIn.Runtime.OwnerLaneCell α) : BaseIO Nat := do
  let n ← ocDropOwnerCell cell
  pure n.toNat

private def bNat (act : BaseIO UInt64) : BaseIO Nat := do
  let v ← act
  pure v.toNat

/-- OC1: exact stored values and old values through the public Lean API, then the direct native export lifecycle
with counted payloads and finalizer counts. -/
private def runOC1 : IO UInt32 := do
  ocPayloadReset

  let cell ← LeanIn.Runtime.OwnerLaneCell.new (11 : Nat)
  let leanNewGet ← LeanIn.Runtime.OwnerLaneCell.get cell
  LeanIn.Runtime.OwnerLaneCell.set cell (22 : Nat)
  let leanSetGet ← LeanIn.Runtime.OwnerLaneCell.get cell
  let leanSwapOld ← LeanIn.Runtime.OwnerLaneCell.swap cell (33 : Nat)
  let leanSwapNew ← LeanIn.Runtime.OwnerLaneCell.get cell
  let curOwned ← LeanIn.Runtime.OwnerLaneCell.get cell
  LeanIn.Runtime.OwnerLaneCell.set cell curOwned
  let leanSameSetGet ← LeanIn.Runtime.OwnerLaneCell.get cell
  LeanIn.Runtime.OwnerLaneCell.markOnPublish cell
  let leanPublishedSwapOld ← LeanIn.Runtime.OwnerLaneCell.swap cell (44 : Nat)
  let leanPublishedGet ← LeanIn.Runtime.OwnerLaneCell.get cell
  LeanIn.Runtime.OwnerLaneCell.destroy cell
  LeanIn.Runtime.OwnerLaneCell.destroy cell

  oc1NativeRun
  let nativeGetTag ← bNat oc1NativeGetTag
  let nativeGetMt ← bNat oc1NativeGetMt
  let nativeGetRc ← bNat oc1NativeGetRc
  let nativeStoredRcAfterAliasDrop ← bNat oc1NativeStoredRcAfterAliasDrop
  let nativeSetTag ← bNat oc1NativeSetTag
  let nativeSetFinalized ← bNat oc1NativeSetFinalized
  let nativeSwapOldTag ← bNat oc1NativeSwapOldTag
  let nativeSwapOldRc ← bNat oc1NativeSwapOldRc
  let nativeSwapOldMt ← bNat oc1NativeSwapOldMt
  let nativeSwapFinalized ← bNat oc1NativeSwapFinalized
  let nativeDestroyFinalized ← bNat oc1NativeDestroyFinalized
  let nativeRepeatDestroyFinalized ← bNat oc1NativeRepeatDestroyFinalized
  let nativeShellAfterDestroyFinalized ← bNat oc1NativeShellAfterDestroyFinalized
  let nativeLiteralShellBefore ← bNat oc1NativeLiteralShellBefore
  let nativeLiteralShellAfter ← bNat oc1NativeLiteralShellAfter

  say (s!"record:pinnedOwnerCell|case=OC1|leanNewGet={leanNewGet}|leanSetGet={leanSetGet}" ++
    s!"|leanSwapOld={leanSwapOld}|leanSwapNew={leanSwapNew}|leanSameSetGet={leanSameSetGet}" ++
    s!"|leanPublishedSwapOld={leanPublishedSwapOld}|leanPublishedGet={leanPublishedGet}" ++
    s!"|nativeGetTag={nativeGetTag}|nativeGetMt={nativeGetMt}|nativeGetRc={nativeGetRc}" ++
    s!"|nativeStoredRcAfterAliasDrop={nativeStoredRcAfterAliasDrop}" ++
    s!"|nativeSetTag={nativeSetTag}|nativeSetFinalized={nativeSetFinalized}" ++
    s!"|nativeSwapOldTag={nativeSwapOldTag}|nativeSwapOldRc={nativeSwapOldRc}" ++
    s!"|nativeSwapOldMt={nativeSwapOldMt}|nativeSwapFinalized={nativeSwapFinalized}" ++
    s!"|nativeDestroyFinalized={nativeDestroyFinalized}" ++
    s!"|nativeRepeatDestroyFinalized={nativeRepeatDestroyFinalized}" ++
    s!"|nativeShellAfterDestroyFinalized={nativeShellAfterDestroyFinalized}" ++
    s!"|nativeLiteralShellBefore={nativeLiteralShellBefore}" ++
    s!"|nativeLiteralShellAfter={nativeLiteralShellAfter}|done=1")
  pure 0

/-- OC2: the unpublished set/swap loop, the affirmative `IO.Ref` control, explicit publication and published
writes, and release of a published payload and published shell on a freshly spawned worker. -/
private def runOC2 : IO UInt32 := do
  ocPayloadReset

  let mut unpubOps := 0
  let mut unpubUnmarkedStored := 0
  let mut rcOk := true
  let p1000 ← ocPayloadNew 1000
  let cell ← LeanIn.Runtime.OwnerLaneCell.new p1000
  for i in List.range 128 do
    let setTag := 1100 + i
    let pset ← ocPayloadNew (UInt64.ofNat setTag)
    LeanIn.Runtime.OwnerLaneCell.set cell pset
    unpubOps := unpubOps + 1
    let a1 ← LeanIn.Runtime.OwnerLaneCell.get cell
    let t1 ← ptag a1
    let mt1 ← pmt a1
    let rc1 ← prc a1
    ocPayloadDrop a1
    let a2 ← LeanIn.Runtime.OwnerLaneCell.get cell
    let t2 ← ptag a2
    let mt2 ← pmt a2
    let rc2 ← prc a2
    ocPayloadDrop a2
    let setObserved := t1 == setTag && t2 == setTag && mt1 == 0 && mt2 == 0
    if setObserved then unpubUnmarkedStored := unpubUnmarkedStored + 1
    if !(rc1 == 2 && rc2 == 2) then rcOk := false
    let swapTag := 1200 + i
    let pswap ← ocPayloadNew (UInt64.ofNat swapTag)
    let old ← LeanIn.Runtime.OwnerLaneCell.swap cell pswap
    let oldTag ← ptag old
    let oldRc ← prc old
    let oldMt ← pmt old
    ocPayloadDrop old
    unpubOps := unpubOps + 1
    let b1 ← LeanIn.Runtime.OwnerLaneCell.get cell
    let bt1 ← ptag b1
    let bmt1 ← pmt b1
    let brc1 ← prc b1
    ocPayloadDrop b1
    let b2 ← LeanIn.Runtime.OwnerLaneCell.get cell
    let bt2 ← ptag b2
    let bmt2 ← pmt b2
    let brc2 ← prc b2
    ocPayloadDrop b2
    let swapObserved :=
      oldTag == setTag && oldMt == 0 && bt1 == swapTag && bt2 == swapTag && bmt1 == 0 && bmt2 == 0
    if swapObserved then unpubUnmarkedStored := unpubUnmarkedStored + 1
    if !(oldRc == 1 && brc1 == 2 && brc2 == 2) then rcOk := false

  let unpubRcInvariant := if rcOk then 1 else 0
  let unpubFinalized ← finalizers
  let curGet ← LeanIn.Runtime.OwnerLaneCell.get cell
  let unpubStoredTag ← ptag curGet
  let unpubStoredMt ← pmt curGet
  let unpubGetAliasRc ← prc curGet
  ocPayloadDrop curGet
  let curGet2 ← LeanIn.Runtime.OwnerLaneCell.get cell
  let unpubSecondGetAliasRc ← prc curGet2
  ocPayloadDrop curGet2
  LeanIn.Runtime.OwnerLaneCell.destroy cell
  let unpubDestroyFinalized ← finalizers
  LeanIn.Runtime.OwnerLaneCell.destroy cell
  let unpubRepeatDestroyFinalized ← finalizers
  let unpubShellFinalized ← dropCellCount cell

  let p2000 ← ocPayloadNew 2000
  let r ← IO.mkRef p2000
  ocMarkShellMt r
  let ioRefShellMt ← bNat (ocIsMtObj r)
  let p2001 ← ocPayloadNew 2001
  r.set p2001
  let g1 ← r.get
  let ioRefStoredTag ← ptag g1
  let ioRefStoredMt ← pmt g1
  ocPayloadDrop g1
  let p2002 ← ocPayloadNew 2002
  let ioOld ← r.swap p2002
  let ioRefSwapOldTag ← ptag ioOld
  let ioRefSwapOldMt ← pmt ioOld
  ocPayloadDrop ioOld
  let g2 ← r.get
  let ioRefSwapNewTag ← ptag g2
  let ioRefSwapNewMt ← pmt g2
  ocPayloadDrop g2

  let p3000 ← ocPayloadNew 3000
  let pubCell ← LeanIn.Runtime.OwnerLaneCell.new p3000
  let beforeGet ← LeanIn.Runtime.OwnerLaneCell.get pubCell
  let publishBeforeMt ← pmt beforeGet
  ocPayloadDrop beforeGet
  LeanIn.Runtime.OwnerLaneCell.markOnPublish pubCell
  let afterGet ← LeanIn.Runtime.OwnerLaneCell.get pubCell
  let publishAfterMt ← pmt afterGet
  ocPayloadDrop afterGet
  let getAgain ← LeanIn.Runtime.OwnerLaneCell.get pubCell
  let publishGetMt ← pmt getAgain
  ocPayloadDrop getAgain
  LeanIn.Runtime.OwnerLaneCell.markOnPublish pubCell
  let secondGet ← LeanIn.Runtime.OwnerLaneCell.get pubCell
  let publishSecondMarkMt ← pmt secondGet
  ocPayloadDrop secondGet
  let publishBaseFinalized ← finalizers
  let p3001 ← ocPayloadNew 3001
  LeanIn.Runtime.OwnerLaneCell.set pubCell p3001
  let setGet ← LeanIn.Runtime.OwnerLaneCell.get pubCell
  let publishSetTag ← ptag setGet
  let publishSetMt ← pmt setGet
  ocPayloadDrop setGet
  let publishSetFinalized ← finalizers
  let p3002 ← ocPayloadNew 3002
  let oldPub ← LeanIn.Runtime.OwnerLaneCell.swap pubCell p3002
  let publishSwapOldTag ← ptag oldPub
  let publishSwapOldMt ← pmt oldPub
  ocPayloadDrop oldPub
  let newPubGet ← LeanIn.Runtime.OwnerLaneCell.get pubCell
  let publishSwapNewTag ← ptag newPubGet
  let publishSwapNewMtObserved ← pmt newPubGet
  ocPayloadDrop newPubGet
  let publishSwapNewMt := if publishSwapNewTag == 3002 then publishSwapNewMtObserved else 0
  let publishSwapFinalized ← finalizers
  LeanIn.Runtime.OwnerLaneCell.destroy pubCell
  let publishDestroyFinalized ← finalizers
  LeanIn.Runtime.OwnerLaneCell.destroy pubCell
  let publishRepeatDestroyFinalized ← finalizers
  let publishShellFinalized ← dropCellCount pubCell

  let p4000 ← ocPayloadNew 4000
  let wCell ← LeanIn.Runtime.OwnerLaneCell.new p4000
  LeanIn.Runtime.OwnerLaneCell.markOnPublish wCell
  let p4001 ← ocPayloadNew 4001
  let oldWorker ← LeanIn.Runtime.OwnerLaneCell.swap wCell p4001
  let workerValueMt ← pmt oldWorker
  let workerValueBeforeFinalized ← finalizers
  let workerValueDifferentThread ← bNat (ocWorkerReleasePayload oldWorker)
  let workerValueAfterFinalized ← finalizers
  LeanIn.Runtime.OwnerLaneCell.destroy wCell
  let _ ← dropCellCount wCell

  let p5000 ← ocPayloadNew 5000
  let wCell2 ← LeanIn.Runtime.OwnerLaneCell.new p5000
  LeanIn.Runtime.OwnerLaneCell.markOnPublish wCell2
  let storedGet ← LeanIn.Runtime.OwnerLaneCell.get wCell2
  let workerCellStoredMt ← pmt storedGet
  ocPayloadDrop storedGet
  let workerCellBeforeFinalized ← finalizers
  let workerCellDifferentThread ← bNat (ocWorkerReleaseCell wCell2)
  let workerCellAfterFinalized ← finalizers

  say (s!"record:pinnedOwnerCell|case=OC2|unpubOps={unpubOps}" ++
    s!"|unpubUnmarkedStored={unpubUnmarkedStored}|unpubRcInvariant={unpubRcInvariant}" ++
    s!"|unpubFinalized={unpubFinalized}|unpubStoredTag={unpubStoredTag}" ++
    s!"|unpubStoredMt={unpubStoredMt}|unpubGetAliasRc={unpubGetAliasRc}" ++
    s!"|unpubSecondGetAliasRc={unpubSecondGetAliasRc}" ++
    s!"|unpubDestroyFinalized={unpubDestroyFinalized}" ++
    s!"|unpubRepeatDestroyFinalized={unpubRepeatDestroyFinalized}" ++
    s!"|unpubShellFinalized={unpubShellFinalized}" ++
    s!"|ioRefShellMt={ioRefShellMt}|ioRefStoredTag={ioRefStoredTag}" ++
    s!"|ioRefStoredMt={ioRefStoredMt}|ioRefSwapOldTag={ioRefSwapOldTag}" ++
    s!"|ioRefSwapOldMt={ioRefSwapOldMt}|ioRefSwapNewTag={ioRefSwapNewTag}" ++
    s!"|ioRefSwapNewMt={ioRefSwapNewMt}|publishBeforeMt={publishBeforeMt}" ++
    s!"|publishAfterMt={publishAfterMt}|publishGetMt={publishGetMt}" ++
    s!"|publishSecondMarkMt={publishSecondMarkMt}|publishSetTag={publishSetTag}" ++
    s!"|publishSetMt={publishSetMt}|publishSwapOldTag={publishSwapOldTag}" ++
    s!"|publishSwapOldMt={publishSwapOldMt}|publishSwapNewMt={publishSwapNewMt}" ++
    s!"|publishBaseFinalized={publishBaseFinalized}" ++
    s!"|publishSetFinalized={publishSetFinalized}" ++
    s!"|publishSwapFinalized={publishSwapFinalized}" ++
    s!"|publishDestroyFinalized={publishDestroyFinalized}" ++
    s!"|publishRepeatDestroyFinalized={publishRepeatDestroyFinalized}" ++
    s!"|publishShellFinalized={publishShellFinalized}|workerValueMt={workerValueMt}" ++
    s!"|workerValueDifferentThread={workerValueDifferentThread}" ++
    s!"|workerValueBeforeFinalized={workerValueBeforeFinalized}" ++
    s!"|workerValueAfterFinalized={workerValueAfterFinalized}" ++
    s!"|workerCellStoredMt={workerCellStoredMt}" ++
    s!"|workerCellDifferentThread={workerCellDifferentThread}" ++
    s!"|workerCellBeforeFinalized={workerCellBeforeFinalized}" ++
    s!"|workerCellAfterFinalized={workerCellAfterFinalized}|done=1")
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OC1"] => runOC1
  | ["OC2"] => runOC2
  | _ =>
      IO.eprintln "usage: OC-caller OC1|OC2"
      (← IO.getStderr).flush
      pure 2
