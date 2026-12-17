module

import Std

/-!
# Pinned-lane batch scenarios (test-only)

Compiled into a temporary scratch directory by `tests/pinned-lane-contract.sh`; never imported by `LeanIn`.
This fixture drives the bench copy of the pinned cell (`c/pinned_cell.c` compiled with
`-DPINNED_CELL_BENCH_ONLY`) through its native entry points and the existing bench probes. It runs one
scenario selected by argv (`PL3`, `PL4` or `PL5`), is deterministic and single-threaded, and prints exactly one
`pl|scenario=<name>|...|done=1` record. A staged premise that cannot be reached exits 2; an observed value that
violates a scenario relation is recorded for the shell to assert.
-/

opaque Cell : Type
opaque Payload : Type

@[extern "np_pinned_bench_cell_new"] opaque cellNew : IO Cell
@[extern "np_pinned_bench_cell_push_owner"] opaque pushOwner {α : Type} (cell : @& Cell)
  (item : α) : BaseIO Unit
@[extern "np_pinned_bench_cell_try_push_foreign"] opaque tryPushForeign {α : Type} (cell : @& Cell)
  (item : α) : BaseIO UInt64
@[extern "np_pinned_bench_cell_push_after_close"] opaque pushAfterClose {α : Type} (cell : @& Cell)
  (item : α) : BaseIO Unit
@[extern "np_pinned_bench_cell_take"] opaque takeItem {α : Type} (cell : @& Cell) :
  BaseIO (Option α)
@[extern "np_pinned_bench_cell_depth"] opaque cellDepth (cell : @& Cell) : BaseIO UInt64
@[extern "np_pinned_bench_cell_taken"] opaque cellTaken (cell : @& Cell) : BaseIO UInt64
@[extern "np_pinned_bench_cell_ready"] opaque cellReady (cell : @& Cell) : BaseIO UInt64
@[extern "np_pinned_bench_cell_prefer"] opaque cellPrefer (cell : @& Cell) : BaseIO UInt64
@[extern "np_pinned_bench_cell_set_prefer"] opaque setPrefer (cell : @& Cell)
  (value : UInt64) : BaseIO Unit
@[extern "np_pinned_bench_cell_close"] opaque closeAdmission (cell : @& Cell) : BaseIO Unit
@[extern "np_pinned_bench_cell_destroy"] opaque destroyCell (cell : @& Cell) : BaseIO Unit
@[extern "np_pinned_bench_cell_is_destroyed"] opaque isDestroyed (cell : @& Cell) :
  BaseIO UInt64

@[extern "np_pinned_probe_payload_new"] opaque payloadNew (tag : UInt64) : IO Payload
@[extern "np_pinned_probe_payload_tag"] opaque payloadTag (p : @& Payload) : BaseIO UInt64
@[extern "np_pinned_probe_payload_finalizers"] opaque payloadFinalizers : BaseIO UInt64
@[extern "np_pinned_probe_reset"] opaque resetProbe : BaseIO Unit
@[extern "np_pinned_probe_push_mt_sample"] opaque pushMtSample : BaseIO UInt64
@[extern "np_pinned_probe_lock_attempts"] opaque lockAttempts : BaseIO UInt64
@[extern "np_pinned_probe_reset_lock_attempts"] opaque resetLockAttempts : BaseIO Unit
@[extern "np_pinned_probe_is_mt"] opaque isMt {α : Type} (o : @& α) : BaseIO UInt64
@[extern "np_pinned_probe_rc"] opaque rcOf {α : Type} (o : @& α) : BaseIO UInt64

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def commaJoin (tags : List Nat) : String :=
  match tags with
  | [] => ""
  | t :: rest => rest.foldl (fun (acc : String) (x : Nat) => acc ++ "," ++ toString x) (toString t)

/-- Take one item and release its payload before returning its tag; `none` means the cell returned none. -/
private def takeTag (cell : Cell) : IO (Option Nat) := do
  let taken ← takeItem (α := Payload) cell
  match taken with
  | none => pure none
  | some p =>
      let tag ← payloadTag p
      pure (some tag.toNat)

/-- A foreign push together with the payload's sampled MT state; the caller decides whether refusal is staged. -/
private def foreignPushTag (cell : Cell) (tag : Nat) : IO (UInt64 × UInt64) := do
  let p ← payloadNew tag.toUInt64
  let admitted ← tryPushForeign cell p
  let mt ← pushMtSample
  pure (admitted, mt)

/-- The established retained-alias refused-payload probe: the payload is read before and after the refused
foreign push while the Lean alias keeps its owned reference live; the alias is dropped when this function
returns. -/
private def refusedPush (cell : Cell) (tag : Nat) : IO (UInt64 × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let p ← payloadNew tag.toUInt64
  let preMt ← isMt p
  let rcBefore ← rcOf p
  let admitted ← tryPushForeign cell p
  let postMt ← isMt p
  let rcAfter ← rcOf p
  let readable ← payloadTag p
  let readableBit : UInt64 := if readable == tag.toUInt64 then 1 else 0
  pure (admitted, preMt, postMt, rcBefore, rcAfter, readableBit)

private partial def drainLoop (cell : Cell) (fuel : Nat) (acc : List Nat) :
    IO (List Nat × Bool) := do
  if fuel == 0 then
    throw (IO.userError "PinnedCell bench: drain did not return none within 64 takes")
  match ← takeTag cell with
  | none => pure (acc.reverse, true)
  | some tag => drainLoop cell (fuel - 1) (tag :: acc)

private partial def drainWithFirstPrefer (cell : Cell) (fuel : Nat) (acc : List Nat)
    (firstPrefer : Option UInt64) : IO (List Nat × Bool × Option UInt64) := do
  if fuel == 0 then
    throw (IO.userError "PinnedCell bench: drain did not return none within 64 takes")
  match ← takeTag cell with
  | none => pure (acc.reverse, true, firstPrefer)
  | some tag =>
      let fp ←
        match firstPrefer with
        | some _ => pure firstPrefer
        | none =>
            let v ← cellPrefer cell
            pure (some v)
      drainWithFirstPrefer cell (fuel - 1) (tag :: acc) fp

private def runPL3 : IO UInt32 := do
  resetProbe
  let cell ← cellNew
  let ownerTag : Nat := 100
  let ownerPayload ← payloadNew ownerTag.toUInt64
  pushOwner cell ownerPayload
  let ownerPushMt ← pushMtSample
  let foreignTags : List Nat := [101, 102, 103, 104, 105, 106, 107, 108]
  let mut admittedCount : Nat := 0
  let mut foreignPushMt : UInt64 := 0
  for tag in foreignTags do
    let (admitted, mt) ← foreignPushTag cell tag
    foreignPushMt := mt
    if admitted != 1 then
      throw (IO.userError s!"PinnedCell bench: PL3 foreign push tag {tag} was refused")
    admittedCount := admittedCount + 1
  let preDepth ← cellDepth cell
  let preTaken ← cellTaken cell
  let preReady ← cellReady cell
  setPrefer cell 1
  resetLockAttempts
  let (order, drainReturnedNone, firstPrefer) ← drainWithFirstPrefer cell 64 [] none
  let preferAfterFirstTake ←
    match firstPrefer with
    | some v => pure v
    | none => cellPrefer cell
  let takeLockAttempts ← lockAttempts
  let postDepth ← cellDepth cell
  let postTaken ← cellTaken cell
  let postReady ← cellReady cell
  let finalizers ← payloadFinalizers
  say (s!"pl|scenario=PL3|ownerTag={ownerTag}|ownerPushMt={ownerPushMt.toNat}" ++
    s!"|foreignPushed={commaJoin foreignTags}|admittedCount={admittedCount}" ++
    s!"|foreignPushMt={foreignPushMt.toNat}|preDepth={preDepth.toNat}" ++
    s!"|preTaken={preTaken.toNat}|preReady={preReady.toNat}" ++
    s!"|preferAfterFirstTake={preferAfterFirstTake.toNat}" ++
    s!"|takeOrder={commaJoin order}|drainReturnedNone={if drainReturnedNone then 1 else 0}" ++
    s!"|takeLockAttempts={takeLockAttempts.toNat}|postDepth={postDepth.toNat}" ++
    s!"|postTaken={postTaken.toNat}|postReady={postReady.toNat}" ++
    s!"|payloadFinalizers={finalizers.toNat}|done=1")
  return 0

private def runPL4 : IO UInt32 := do
  resetProbe
  let cell ← cellNew
  let pushedTags : List Nat := [201, 202, 203, 204]
  for tag in pushedTags do
    let (admitted, _) ← foreignPushTag cell tag
    if admitted != 1 then
      throw (IO.userError s!"PinnedCell bench: PL4 initial foreign push tag {tag} was refused")
  let preDepth ← cellDepth cell
  let preReady ← cellReady cell
  resetLockAttempts
  let firstTake ← takeTag cell
  let firstTakeLockAttempts ← lockAttempts
  let firstTakeTag := match firstTake with
    | some t => t
    | none => 0
  let firstPrefix := match firstTake with
    | some t => [t]
    | none => []
  let readyAfterFirstTake ← cellReady cell
  let depthAfterFirstTake ← cellDepth cell
  let takenAfterFirstTake ← cellTaken cell
  let refillTag : Nat := 205
  let refillPayload ← payloadNew refillTag.toUInt64
  let refillAdmitted ← tryPushForeign cell refillPayload
  let readyAfterRefill ← cellReady cell
  let depthAfterRefill ← cellDepth cell
  resetLockAttempts
  let (restOrder, drainReturnedNone) ← drainLoop cell 64 []
  let drainLockAttempts ← lockAttempts
  let postDepth ← cellDepth cell
  let postTaken ← cellTaken cell
  let postReady ← cellReady cell
  let controlCell ← cellNew
  let controlPayload ← payloadNew 206
  let controlAdmitted ← tryPushForeign controlCell controlPayload
  if controlAdmitted != 1 then
    throw (IO.userError "PinnedCell bench: PL4 control foreign push was refused")
  let _ ← takeTag controlCell
  let controlReady ← cellReady controlCell
  let controlDepth ← cellDepth controlCell
  let controlTaken ← cellTaken controlCell
  let emptyTake ← takeTag controlCell
  let controlEmptyTake := match emptyTake with
    | none => 1
    | some _ => 0
  let finalizers ← payloadFinalizers
  say (s!"pl|scenario=PL4|pushed={commaJoin pushedTags}|preDepth={preDepth.toNat}" ++
    s!"|preReady={preReady.toNat}|firstTakeTag={firstTakeTag}" ++
    s!"|firstTakeLockAttempts={firstTakeLockAttempts.toNat}" ++
    s!"|readyAfterFirstTake={readyAfterFirstTake.toNat}" ++
    s!"|depthAfterFirstTake={depthAfterFirstTake.toNat}" ++
    s!"|takenAfterFirstTake={takenAfterFirstTake.toNat}" ++
    s!"|refillTag={refillTag}|refillAdmitted={refillAdmitted.toNat}" ++
    s!"|readyAfterRefill={readyAfterRefill.toNat}|depthAfterRefill={depthAfterRefill.toNat}" ++
    s!"|takeOrder={commaJoin (firstPrefix ++ restOrder)}" ++
    s!"|drainReturnedNone={if drainReturnedNone then 1 else 0}" ++
    s!"|drainLockAttempts={drainLockAttempts.toNat}|postDepth={postDepth.toNat}" ++
    s!"|postTaken={postTaken.toNat}|postReady={postReady.toNat}" ++
    s!"|controlReady={controlReady.toNat}|controlDepth={controlDepth.toNat}" ++
    s!"|controlTaken={controlTaken.toNat}|controlEmptyTake={controlEmptyTake}" ++
    s!"|payloadFinalizers={finalizers.toNat}|done=1")
  return 0

private def runPL5 : IO UInt32 := do
  resetProbe
  let cell ← cellNew
  let foreignTags : List Nat := [10, 11, 12]
  for tag in foreignTags do
    let (admitted, _) ← foreignPushTag cell tag
    if admitted != 1 then
      throw (IO.userError s!"PinnedCell bench: PL5 initial foreign push tag {tag} was refused")
  let firstTake ← takeTag cell
  let firstTakeTag := match firstTake with
    | some t => t
    | none => 0
  let firstPrefix := match firstTake with
    | some t => [t]
    | none => []
  closeAdmission cell
  let refusedTag : Nat := 20
  let (refusedAdmission, refusedPreMt, refusedPostMt, refusedRcBefore, refusedRcAfter,
      refusedReadable) ← refusedPush cell refusedTag
  let afterCloseTags : List Nat := [30, 31]
  for tag in afterCloseTags do
    let p ← payloadNew tag.toUInt64
    pushAfterClose cell p
  let preDrainDepth ← cellDepth cell
  let preDrainTaken ← cellTaken cell
  let preDrainReady ← cellReady cell
  resetLockAttempts
  let (restOrder, drainReturnedNone) ← drainLoop cell 64 []
  let drainLockAttempts ← lockAttempts
  let postDrainDepth ← cellDepth cell
  let postDrainTaken ← cellTaken cell
  let postDrainReady ← cellReady cell
  let finalizersBeforeDestroy ← payloadFinalizers
  let destroyTailTag : Nat := 40
  let tailPayload ← payloadNew destroyTailTag.toUInt64
  pushAfterClose cell tailPayload
  let preDestroyDepth ← cellDepth cell
  let preDestroyTaken ← cellTaken cell
  destroyCell cell
  let destroyed ← isDestroyed cell
  let finalizersAfterDestroy ← payloadFinalizers
  let postDestroyDepth ← cellDepth cell
  let postDestroyTaken ← cellTaken cell
  let postDestroyReady ← cellReady cell
  let lateOwnerPayload ← payloadNew 50
  pushOwner cell lateOwnerPayload
  let lateForeignPayload ← payloadNew 51
  let lateForeignAdmission ← tryPushForeign cell lateForeignPayload
  let lateAfterClosePayload ← payloadNew 52
  pushAfterClose cell lateAfterClosePayload
  let finalizersAfterLate ← payloadFinalizers
  let postLateDepth ← cellDepth cell
  let postLateTaken ← cellTaken cell
  let postLateReady ← cellReady cell
  let destroyedAfterLate ← isDestroyed cell
  destroyCell cell
  let finalizersAfterSecondDestroy ← payloadFinalizers
  say (s!"pl|scenario=PL5|foreignPushed={commaJoin foreignTags}" ++
    s!"|afterClosePushed={commaJoin afterCloseTags}|firstTakeTag={firstTakeTag}" ++
    s!"|refusedAdmission={refusedAdmission.toNat}|refusedPreMt={refusedPreMt.toNat}" ++
    s!"|refusedPostMt={refusedPostMt.toNat}|refusedRcBefore={refusedRcBefore.toNat}" ++
    s!"|refusedRcAfter={refusedRcAfter.toNat}|refusedReadable={refusedReadable.toNat}" ++
    s!"|takeOrder={commaJoin (firstPrefix ++ restOrder)}" ++
    s!"|preDrainDepth={preDrainDepth.toNat}|preDrainTaken={preDrainTaken.toNat}" ++
    s!"|preDrainReady={preDrainReady.toNat}" ++
    s!"|drainReturnedNone={if drainReturnedNone then 1 else 0}" ++
    s!"|drainLockAttempts={drainLockAttempts.toNat}" ++
    s!"|postDrainDepth={postDrainDepth.toNat}|postDrainTaken={postDrainTaken.toNat}" ++
    s!"|postDrainReady={postDrainReady.toNat}" ++
    s!"|finalizersBeforeDestroy={finalizersBeforeDestroy.toNat}" ++
    s!"|destroyTailTag={destroyTailTag}|preDestroyDepth={preDestroyDepth.toNat}" ++
    s!"|preDestroyTaken={preDestroyTaken.toNat}|destroyed={destroyed.toNat}" ++
    s!"|finalizersAfterDestroy={finalizersAfterDestroy.toNat}" ++
    s!"|postDestroyDepth={postDestroyDepth.toNat}|postDestroyTaken={postDestroyTaken.toNat}" ++
    s!"|postDestroyReady={postDestroyReady.toNat}" ++
    s!"|lateForeignAdmission={lateForeignAdmission.toNat}" ++
    s!"|finalizersAfterLate={finalizersAfterLate.toNat}" ++
    s!"|postLateDepth={postLateDepth.toNat}|postLateTaken={postLateTaken.toNat}" ++
    s!"|postLateReady={postLateReady.toNat}|destroyedAfterLate={destroyedAfterLate.toNat}" ++
    s!"|finalizersAfterSecondDestroy={finalizersAfterSecondDestroy.toNat}|done=1")
  return 0

public def main (args : List String) : IO UInt32 := do
  try
    match args with
    | ["PL3"] => runPL3
    | ["PL4"] => runPL4
    | ["PL5"] => runPL5
    | _ =>
        IO.eprintln "PinnedCell bench: setup error: usage: BatchScenarios PL3|PL4|PL5"
        return 2
  catch e =>
    IO.eprintln s!"PinnedCell bench: setup error: {e.toString}"
    return 2
