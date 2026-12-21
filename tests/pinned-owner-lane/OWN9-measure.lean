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
@[extern "ol_peer_read_all_hex"] opaque peerReadAllHex (slot : UInt32) (cap : UInt32) : IO String
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedSendMeasure: invalid count argument: {s}")

private def payload64 : ByteArray :=
  ByteArray.mk (Array.replicate 64 (0x61 : UInt8))

private def chunks64 : Array ByteArray :=
  let part := ByteArray.mk (Array.replicate 32 (0x61 : UInt8))
  #[part, ByteArray.empty, part]

private partial def directByteLoop (pc : Runtime.PinnedConn) (payload : ByteArray) :
    Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendOnDeliverRoute pc payload
      let n ← directByteLoop pc payload k
      match r with
      | .ok () => pure (n + 1)
      | .error _ => pure n

private partial def directVectorLoop (pc : Runtime.PinnedConn)
    (chunks : Array ByteArray) : Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks
      let n ← directVectorLoop pc chunks k
      match r with
      | .ok () => pure (n + 1)
      | .error _ => pure n

private partial def pinnedByteLoop (pc : Runtime.PinnedConn) (payload : ByteArray) :
    Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let _ ← Runtime.PinnedConn.send pc payload
      let n ← pinnedByteLoop pc payload k
      pure (n + 1)

private partial def pinnedVectorLoop (pc : Runtime.PinnedConn)
    (chunks : Array ByteArray) : Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let _ ← Runtime.PinnedConn.sendAll pc chunks
      let n ← pinnedVectorLoop pc chunks k
      pure (n + 1)

private partial def fallbackControlLoop (pc : Runtime.PinnedConn) (payload : ByteArray) :
    Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendOnDeliverRoute pc payload
      let n ← fallbackControlLoop pc payload k
      match r with
      | .ok () => pure (n + 1)
      | .error _ => pure n

private def mkCtx (e : Sched.Executor LeanIn.Task.Item 256) (tok : LeanIn.Task.Cancel) :
    LeanIn.Task.Ctx :=
  LeanIn.Task.Ctx.at tok
    (fun _ it => Runtime.sharedPush e it)
    (Runtime.sharedPush e)
    (fun n it => Sched.Executor.tryPushPinnedRaw e n (LeanIn.Task.Item.sendable it).val)
    (Sched.Executor.ownerToken e)
    ({} : LeanIn.Task.Local)
    0
    none
    (some (Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)))
    (Runtime.ownerIdentities e)

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private abbrev ConnResult (α : Type) : Type :=
  Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)

private def bodyFor (mode : String) (n : Nat) :
    Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Nat) :=
  fun pc => do
    let got ←
      match mode with
      | "direct-byte" => directByteLoop pc payload64 n
      | "direct-vector" => directVectorLoop pc chunks64 n
      | "pinned-byte" => pinnedByteLoop pc payload64 n
      | "pinned-vector" => pinnedVectorLoop pc chunks64 n
      | "fallback-control" => do
          let _ ← Runtime.PinnedConn.close pc
          fallbackControlLoop pc payload64 n
      | _ => throw (IO.userError s!"pinnedSendMeasure: unknown mode: {mode}")
    pure (.ok got)

private def runMeasure (n : Nat) (mode : String) : IO UInt32 := do
  match mode with
  | "direct-byte" | "direct-vector" | "pinned-byte" | "pinned-vector"
  | "fallback-control" => pure ()
  | _ => throw (IO.userError s!"pinnedSendMeasure: unknown mode: {mode}")
  let sentCell ← Std.Mutex.new (none : Option Nat)
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedSendMeasure: peer listener did not bind")
  let expectedBytes := if mode == "fallback-control" then 0 else n * 64
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let addr := Runtime.loopback port.toUInt16
  let body := bodyFor mode n
  let caller : LeanIn.Task.Async Unit := do
    let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let cell ← LeanIn.Task.Join.new
    (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun (res : ConnResult Nat) _ => do
        match res with
        | .ok (.done got) => sentCell.atomically do set (some got)
        | _ => pure ()
        let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
        pure ()) ctx
    let _ ← awaitJoin cell
    LeanIn.Task.Async.ofIO (Sched.Executor.stop e)
    pure ()
  Runtime.runFresh e caller
  let sentOpt : Option Nat ← sentCell.atomically do pure (← get)
  let sent ← match sentOpt with
    | some k => pure k
    | none => throw (IO.userError "pinnedSendMeasure: no send count recorded")
  let hex ← peerReadAllHex 0 (UInt32.ofNat expectedBytes)
  let _ ← peerClose 0
  let bytes := hex.toUTF8.size / 2
  if bytes != expectedBytes then
    throw (IO.userError s!"pinnedSendMeasure: peer received {bytes} bytes, expected {expectedBytes}")
  IO.println s!"pinnedSendMeasure|n={n}|mode={mode}|sent={sent}|done=1"
  (← IO.getStdout).flush
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["measure", nStr, mode] =>
      try
        let n ← parseNat nStr
        runMeasure n mode
      catch err =>
        IO.eprintln s!"pinnedSendMeasure: setup failure: {err}"
        pure 2
  | _ =>
      IO.eprintln "usage: OWN9-measure measure <N> <mode>"
      pure 2

end PinnedOwnerLaneMeasure

public def main (args : List String) : IO UInt32 :=
  PinnedOwnerLaneMeasure.main args
