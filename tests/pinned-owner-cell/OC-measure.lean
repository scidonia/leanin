module

import LeanIn

/-- Temporary opaque payload type standing in for a generic stored value. Its `Nonempty` instance is a proof
term: it is erased at code generation and is never a runtime argument. -/
opaque OcPayload : Type

axiom ocPayloadNonempty : Nonempty OcPayload

instance : Nonempty OcPayload := ocPayloadNonempty

@[extern "oc_payload_new"] opaque ocPayloadNew (tag : UInt64) : IO OcPayload
@[extern "oc_payload_tag"] opaque ocPayloadTag (p : @& OcPayload) : BaseIO UInt64
@[extern "oc_payload_is_mt"] opaque ocPayloadIsMt (p : @& OcPayload) : BaseIO UInt64
@[extern "oc_payload_drop"] opaque ocPayloadDrop (p : OcPayload) : BaseIO Unit
@[extern "oc_mark_shell_mt"] opaque ocMarkShellMt (r : @& IO.Ref OcPayload) : BaseIO Unit
@[extern "oc_drop_owner_cell"] opaque ocDropOwnerCell {α : Type}
  (cell : LeanIn.Runtime.OwnerLaneCell α) : BaseIO UInt64

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedOwnerCellMeasure: invalid count argument: {s}")

private def pmt (p : @& OcPayload) : BaseIO Nat := do
  let bit ← ocPayloadIsMt p
  pure bit.toNat

private def ptag (p : @& OcPayload) : BaseIO Nat := do
  let tag ← ocPayloadTag p
  pure tag.toNat

private def dropShell {α : Type} (cell : LeanIn.Runtime.OwnerLaneCell α) : BaseIO Unit := do
  let _ ← ocDropOwnerCell cell
  pure ()

private def runOwnerSwap (n : Nat) : IO Nat := do
  let p0 ← ocPayloadNew 0
  let cell ← LeanIn.Runtime.OwnerLaneCell.new p0
  let mut ops := 0
  for i in List.range n do
    let p ← ocPayloadNew (UInt64.ofNat (i + 1))
    let old ← LeanIn.Runtime.OwnerLaneCell.swap cell p
    ocPayloadDrop old
    ops := ops + 1
  let stored ← LeanIn.Runtime.OwnerLaneCell.get cell
  let mt ← pmt stored
  let tag ← ptag stored
  ocPayloadDrop stored
  if mt != 0 then
    throw (IO.userError s!"pinnedOwnerCellMeasure: owner-swap stored MT is {mt}, expected 0")
  if tag != n then
    throw (IO.userError s!"pinnedOwnerCellMeasure: owner-swap stored tag is {tag}, expected {n}")
  LeanIn.Runtime.OwnerLaneCell.destroy cell
  dropShell cell
  pure ops

private def runIoRefSet (n : Nat) : IO Nat := do
  let p0 ← ocPayloadNew 0
  let r ← IO.mkRef p0
  ocMarkShellMt r
  let mut ops := 0
  for i in List.range n do
    let p ← ocPayloadNew (UInt64.ofNat (i + 1))
    r.set p
    ops := ops + 1
  let stored ← r.get
  let mt ← pmt stored
  let tag ← ptag stored
  ocPayloadDrop stored
  if mt != 1 then
    throw (IO.userError s!"pinnedOwnerCellMeasure: io-ref-set stored MT is {mt}, expected 1")
  if tag != n then
    throw (IO.userError s!"pinnedOwnerCellMeasure: io-ref-set stored tag is {tag}, expected {n}")
  pure ops

private def runOwnerPublishedSwap (n : Nat) : IO Nat := do
  let p0 ← ocPayloadNew 0
  let cell ← LeanIn.Runtime.OwnerLaneCell.new p0
  LeanIn.Runtime.OwnerLaneCell.markOnPublish cell
  let mut ops := 0
  for i in List.range n do
    let p ← ocPayloadNew (UInt64.ofNat (i + 1))
    let old ← LeanIn.Runtime.OwnerLaneCell.swap cell p
    ocPayloadDrop old
    ops := ops + 1
  let stored ← LeanIn.Runtime.OwnerLaneCell.get cell
  let mt ← pmt stored
  let tag ← ptag stored
  ocPayloadDrop stored
  if mt != 1 then
    throw (IO.userError s!"pinnedOwnerCellMeasure: owner-published-swap stored MT is {mt}, expected 1")
  if tag != n then
    throw (IO.userError s!"pinnedOwnerCellMeasure: owner-published-swap stored tag is {tag}, expected {n}")
  LeanIn.Runtime.OwnerLaneCell.destroy cell
  dropShell cell
  pure ops

private def runOwnerMarkOnPublish (n : Nat) : IO Nat := do
  let mut ops := 0
  for i in List.range n do
    let p ← ocPayloadNew (UInt64.ofNat (i + 1))
    let cell ← LeanIn.Runtime.OwnerLaneCell.new p
    LeanIn.Runtime.OwnerLaneCell.markOnPublish cell
    let stored ← LeanIn.Runtime.OwnerLaneCell.get cell
    let mt ← pmt stored
    ocPayloadDrop stored
    if mt != 1 then
      throw (IO.userError s!"pinnedOwnerCellMeasure: owner-mark-on-publish stored MT is {mt}, expected 1")
    LeanIn.Runtime.OwnerLaneCell.destroy cell
    dropShell cell
    ops := ops + 1
  pure ops

private def runOwnerNewDestroy (n : Nat) : IO Nat := do
  let mut ops := 0
  for i in List.range n do
    let p ← ocPayloadNew (UInt64.ofNat (i + 1))
    let cell ← LeanIn.Runtime.OwnerLaneCell.new p
    let stored ← LeanIn.Runtime.OwnerLaneCell.get cell
    let mt ← pmt stored
    ocPayloadDrop stored
    if mt != 0 then
      throw (IO.userError s!"pinnedOwnerCellMeasure: owner-new-destroy stored MT is {mt}, expected 0")
    LeanIn.Runtime.OwnerLaneCell.destroy cell
    dropShell cell
    ops := ops + 1
  pure ops

private def runMeasure (n : Nat) (mode : String) : IO UInt32 := do
  let ops ← match mode with
    | "owner-swap" => runOwnerSwap n
    | "io-ref-set" => runIoRefSet n
    | "owner-published-swap" => runOwnerPublishedSwap n
    | "owner-mark-on-publish" => runOwnerMarkOnPublish n
    | "owner-new-destroy" => runOwnerNewDestroy n
    | _ => throw (IO.userError s!"pinnedOwnerCellMeasure: unknown mode: {mode}")
  if ops != n then
    throw (IO.userError s!"pinnedOwnerCellMeasure: completed {ops} ops, expected {n}")
  IO.println s!"pinnedOwnerCellMeasure|n={n}|mode={mode}|ops={ops}|done=1"
  (← IO.getStdout).flush
  pure 0

namespace PinnedOwnerCellMeasure

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["measure", nStr, mode] =>
      try
        let n ← parseNat nStr
        runMeasure n mode
      catch err =>
        IO.eprintln s!"pinnedOwnerCellMeasure: setup failure: {err}"
        pure 2
  | _ =>
      IO.eprintln "usage: OC-measure measure <N> <mode>"
      pure 2

end PinnedOwnerCellMeasure

public def main (args : List String) : IO UInt32 :=
  PinnedOwnerCellMeasure.main args
