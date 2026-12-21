module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Async
import LeanIn.Net.Error

open LeanIn

namespace PinnedOwnerLaneMeasure

@[extern "ol_peer_start"] opaque peerStart : IO UInt32
@[extern "ol_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedMeasure: invalid count argument: {s}")

private def makeControls (mode : String) : IO Runtime.PinnedRecvControls := do
  match mode with
  | "default" =>
      pure { size := 1, deadline := none, stop := none }
  | "armed" =>
      let cell ← LeanIn.Task.Join.new (α := Unit)
      let token ← LeanIn.Task.Cancel.new
      let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cell token
      pure { size := 1, deadline := none, stop := some stop }
  | _ =>
      throw (IO.userError s!"pinnedMeasure: unknown mode: {mode}")

private async def recvLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls)
    (remaining : Nat) (got : Nat) : Nat := do
  if remaining == 0 then
    return got
  else
    let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvWith? c clock controls))
    match r with
    | .ok (some (some bytes)) =>
        if bytes.size == 1 then
          let remaining := remaining - 1
          let got := got + 1
          recurse
        else
          throw (IO.userError "pinnedMeasure: receive returned an unexpected byte count")
    | .ok (some none) =>
        throw (IO.userError "pinnedMeasure: receive reached end of stream early")
    | .ok none =>
        throw (IO.userError "pinnedMeasure: receive timed out")
    | .error _ =>
        throw (IO.userError "pinnedMeasure: receive failed")

private def runMeasure (n : Nat) (mode : String) : IO UInt32 := do
  let controls ← makeControls mode
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedMeasure: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let payload := String.ofList (List.replicate n 'x')
  let writer ← IO.asTask (do
      if n > 0 then
        let ok ← peerWrite 0 payload
        if ok != 1 then
          throw (IO.userError "pinnedMeasure: peer write failed")
      pure ()) _root_.Task.Priority.dedicated
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let caller : LeanIn.Task.Async (Except String Nat) := do
    let res ← Runtime.connectPinned e addr (10000 : UInt32) (fun pc => do
        let r ← (Runtime.PinnedConn.route pc).run
          (fun pc' => recvLoop pc' (Runtime.sharedPush e) clock controls n 0)
        pure r)
    match res with
    | .ok (.done got) => pure (.ok got)
    | .ok (.lost err) => pure (.error s!"pinnedMeasure: connection body failed: {err}")
    | .error _ => pure (.error "pinnedMeasure: connect refused")
  let result ← Runtime.runFresh e caller
  let writerResult ← IO.wait writer
  let _ ← peerClose 0
  Sched.Executor.stop e
  match writerResult with
  | .error err => throw (IO.userError s!"pinnedMeasure: peer writer failed: {err}")
  | .ok () => pure ()
  match result with
  | .error msg => throw (IO.userError msg)
  | .ok got =>
      if got != n then
        throw (IO.userError s!"pinnedMeasure: received {got} bytes, expected {n}")
      IO.println s!"pinnedMeasure|n={n}|mode={mode}|received={got}|done=1"
      (← IO.getStdout).flush
      pure 0


public def main (args : List String) : IO UInt32 := do
  match args with
  | ["measure", nStr, mode] =>
      try
        let n ← parseNat nStr
        runMeasure n mode
      catch err =>
        IO.eprintln s!"pinnedMeasure: setup failure: {err}"
        pure 2
  | _ =>
      IO.eprintln "usage: OWN2-measure measure <N> <default|armed>"
      pure 2

end PinnedOwnerLaneMeasure

public def main (args : List String) : IO UInt32 :=
  PinnedOwnerLaneMeasure.main args
