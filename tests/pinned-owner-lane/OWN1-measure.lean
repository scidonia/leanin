module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor

open LeanIn

namespace PinnedOwnerLaneMeasure

private partial def chain (n acc : Nat) : Runtime.Pinned Nat :=
  match n with
  | 0 => Runtime.Pinned.ret acc
  | k + 1 =>
      Runtime.Pinned.bind (Runtime.Pinned.ret (acc + 1)) (fun v => chain k v)

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedMeasure: invalid count argument: {s}")

private def runMeasure (n : Nat) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let caller : LeanIn.Task.Async (Except String (Nat × Nat)) := do
    let body := chain n 0
    let t0 ← LeanIn.Task.Async.ofIO IO.monoNanosNow
    let started ← Runtime.Pinned.start e body
    match started with
    | .error _ => pure (.error "pinnedMeasure: pinned start refused")
    | .ok h =>
        let settlement ← Runtime.PinnedEntry.await h
        let t1 ← LeanIn.Task.Async.ofIO IO.monoNanosNow
        match settlement with
        | .completed v => pure (.ok (v, t1 - t0))
        | .failed err => pure (.error s!"pinnedMeasure: pinned body failed: {err}")
        | .cancelled err => pure (.error s!"pinnedMeasure: pinned body cancelled: {err}")
        | .laneStopped => pure (.error "pinnedMeasure: pinned lane stopped")
  let result ←
    try
      Runtime.runFresh e caller
    finally
      try
        Runtime.Carriers.stop carriers
      finally
        Runtime.Carriers.join carriers
  match result with
  | .error msg => throw (IO.userError msg)
  | .ok (v, ns) =>
      if v != n then
        throw (IO.userError s!"pinnedMeasure: value {v} does not match n {n}")
      IO.println s!"pinnedMeasure|n={n}|value={v}|ns={ns}"
      (← IO.getStdout).flush
      pure 0


public def main (args : List String) : IO UInt32 := do
  match args with
  | ["measure", nStr] =>
      try
        let n ← parseNat nStr
        runMeasure n
      catch err =>
        IO.eprintln s!"pinnedMeasure: setup failure: {err}"
        pure 2
  | _ =>
      IO.eprintln "usage: OWN1-measure measure <N>"
      pure 2

end PinnedOwnerLaneMeasure

public def main (args : List String) : IO UInt32 :=
  PinnedOwnerLaneMeasure.main args
