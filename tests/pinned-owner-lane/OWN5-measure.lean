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
@[extern "ol_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "ol_peer_read_all_hex"] opaque peerReadAllHex (slot : UInt32) (cap : UInt32) : IO String
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedSendMeasure: invalid count argument: {s}")

private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private structure Route where
  port : UInt16
  task : _root_.Task (Except IO.Error (Except IO.Error Unit))

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _ => toString e

private def startRoute (e : Sched.Executor LeanIn.Task.Item 256)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) : IO Route := do
  let portCell ← Std.Mutex.new (none : Option UInt16)
  let arrived ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a =>
        portCell.atomically do set (some a.port)
        Event.signal arrived
    | .v6 _ =>
        throw (IO.userError "pinnedSendMeasure: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "pinnedSendMeasure: route published no port")
  pure { port := port, task := task }

private def finishRouteTask (route : Route) : IO (Except IO.Error Unit) := do
  match ← IO.wait route.task with
  | .ok outcome => pure outcome
  | .error err => throw (IO.userError ("pinnedSendMeasure: route task failed: " ++ errorText err))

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
      match r with
      | .ok () =>
          let n ← directByteLoop pc payload k
          pure (n + 1)
      | .error _ => throw (IO.userError "pinnedSendMeasure: direct-byte send failed")

private partial def directVectorLoop (pc : Runtime.PinnedConn)
    (chunks : Array ByteArray) : Nat → Runtime.Pinned Nat
  | 0 => pure 0
  | k + 1 => do
      let r ← Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks
      match r with
      | .ok () =>
          let n ← directVectorLoop pc chunks k
          pure (n + 1)
      | .error _ => throw (IO.userError "pinnedSendMeasure: direct-vector send failed")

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

private async def machineByteLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (payload : ByteArray) (total : Nat) (i : Nat) : Nat := do
  if i < total then
    let r : Except LeanIn.Net.Error Unit :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.sendAsync c payload))
    match r with
    | .ok () =>
        let i := i + 1
        recurse
    | .error _ => throw (IO.userError "pinnedSendMeasure: machine-byte send failed")
  else
    return i

private async def machineVectorLoop (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (chunks : Array ByteArray) (total : Nat) (i : Nat) : Nat := do
  if i < total then
    let r : Except LeanIn.Net.Error Unit :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.sendAllAsync c chunks))
    match r with
    | .ok () =>
        let i := i + 1
        recurse
    | .error _ => throw (IO.userError "pinnedSendMeasure: machine-vector send failed")
  else
    return i

private def runMode (e : Sched.Executor LeanIn.Task.Item 256) (n : Nat) (mode : String) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  match mode with
  | "direct-byte" =>
      let got ← directByteLoop pc payload64 n
      if got != n then throw (IO.userError "pinnedSendMeasure: direct-byte count mismatch")
  | "direct-vector" =>
      let got ← directVectorLoop pc chunks64 n
      if got != n then throw (IO.userError "pinnedSendMeasure: direct-vector count mismatch")
  | "pinned-byte" =>
      let got ← pinnedByteLoop pc payload64 n
      if got != n then throw (IO.userError "pinnedSendMeasure: pinned-byte count mismatch")
  | "pinned-vector" =>
      let got ← pinnedVectorLoop pc chunks64 n
      if got != n then throw (IO.userError "pinnedSendMeasure: pinned-vector count mismatch")
  | "machine-byte" =>
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => machineByteLoop pc' (Runtime.sharedPush e) payload64 n 0)
      match r with
      | .ok got =>
          if got != n then
            throw (IO.userError "pinnedSendMeasure: machine-byte count mismatch")
      | .error err =>
          throw (IO.userError s!"pinnedSendMeasure: machine-byte failed: {err}")
  | "machine-vector" =>
      let r ← (Runtime.PinnedConn.route pc).run
        (fun pc' => machineVectorLoop pc' (Runtime.sharedPush e) chunks64 n 0)
      match r with
      | .ok got =>
          if got != n then
            throw (IO.userError "pinnedSendMeasure: machine-vector count mismatch")
      | .error err =>
          throw (IO.userError s!"pinnedSendMeasure: machine-vector failed: {err}")
  | _ => throw (IO.userError s!"pinnedSendMeasure: unknown mode: {mode}")

private def runMeasure (n : Nat) (mode : String) : IO UInt32 := do
  match mode with
  | "direct-byte" | "direct-vector" | "pinned-byte" | "pinned-vector"
  | "machine-byte" | "machine-vector" => pure ()
  | _ => throw (IO.userError s!"pinnedSendMeasure: unknown mode: {mode}")
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedSendMeasure: peer listener did not bind")
  let _ := port
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let route ← startRoute e (runMode e n mode)
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then
    throw (IO.userError "pinnedSendMeasure: peer connect failed")
  let cap := UInt32.ofNat (n * 64)
  let reader ← IO.asTask (do
      let hex ← peerReadAllHex slot cap
      pure hex) _root_.Task.Priority.dedicated
  let outcome ← finishRouteTask route
  match outcome with
  | .error err =>
      let _ ← peerClose slot
      throw (IO.userError ("pinnedSendMeasure: handler failed: " ++ errorText err))
  | .ok () => pure ()
  let readerOutcome ← IO.wait reader
  let _ ← peerClose slot
  Sched.Executor.stop e
  match readerOutcome with
  | .error err => throw (IO.userError s!"pinnedSendMeasure: peer reader failed: {err}")
  | .ok hex =>
      let bytes := hex.toUTF8.size / 2
      if bytes != n * 64 then
        throw (IO.userError s!"pinnedSendMeasure: peer received {bytes} bytes, expected {n * 64}")
  IO.println s!"pinnedSendMeasure|n={n}|mode={mode}|sent={n}|done=1"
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
      IO.eprintln "usage: OWN5-measure measure <N> <mode>"
      pure 2

end PinnedOwnerLaneMeasure

public def main (args : List String) : IO UInt32 :=
  PinnedOwnerLaneMeasure.main args
