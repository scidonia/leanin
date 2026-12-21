module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Net.Error

open LeanIn

namespace PinnedOwnerLaneContract

@[extern "ol_peer_start"] opaque peerStart : IO UInt32
@[extern "ol_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "ol_peer_read_all_hex"] opaque peerReadAllHex (slot : UInt32) (cap : UInt32) : IO String
@[extern "ol_peer_last_eof"] opaque peerLastEof (slot : UInt32) : IO UInt32
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def netTag : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def netDetail : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m     => m
  | .io m      => m
  | _          => ""

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def optNatText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def settleText {α : Type} : Runtime.PinnedEntrySettlement α → String
  | .completed _ => "completed"
  | .failed _    => "failed"
  | .cancelled _ => "cancelled"
  | .laneStopped => "laneStopped"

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

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := (v.replace "|" "/").replace "\n" " "
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def Rec.rowLine (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← Rec.finding r k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def bump (r : Rec) (k : String) (n : Nat) : IO Nat := do
  let cur ← r.m.atomically do
    match (← get).find? (fun kv => kv.1 == k) with
    | some (_, v) => pure (v.toNat!)
    | none        => pure 0
  let next := cur + n
  Rec.put r k (toString next)
  pure next

private def emitRecord (rec : Rec) (caseId : String) (keys : List String) : IO Unit := do
  let line ← Rec.rowLine rec s!"record:pinnedOwnerLane|case={caseId}" keys
  IO.println line
  (← IO.getStdout).flush

private abbrev SendOutcome := Except LeanIn.Net.Error Unit

private def recordResultOnly (rec : Rec) (pfx : String) : SendOutcome → IO Unit
  | .ok () => Rec.put rec (pfx ++ "Result") "ok"
  | .error _ => Rec.put rec (pfx ++ "Result") "error"

private def recordSendOutcome (rec : Rec) (pfx : String) : SendOutcome → IO Unit
  | .ok () => do
      Rec.put rec (pfx ++ "Result") "ok"
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "DetailLen") "0"
  | .error e => do
      Rec.put rec (pfx ++ "Result") "error"
      Rec.put rec (pfx ++ "ErrKind") (netTag e)
      Rec.put rec (pfx ++ "DetailLen") (toString (netDetail e).toUTF8.size)

private def concatChunks (chunks : Array ByteArray) : ByteArray :=
  chunks.foldl (fun (acc : ByteArray) (c : ByteArray) => acc ++ c) ByteArray.empty

private def peerHexLen (hex : String) : Nat :=
  hex.toUTF8.size / 2

private structure Route where
  port : UInt16
  task : _root_.Task (Except IO.Error (Except IO.Error Unit))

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
        throw (IO.userError "OWN9: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN9: route published no port")
  pure { port := port, task := task }

private def readMetric0 (e : Sched.Executor LeanIn.Task.Item 256) : IO (Option Nat) := do
  match ← Sched.Executor.metrics e with
  | some ms =>
      pure (match listAt? (ms.map (fun c => c.tid.toNat)) 0 with
        | some t => some t
        | none   => none)
  | none => pure none

private def finishRouteTask (route : Route) : IO (Except IO.Error Unit) := do
  match ← IO.wait route.task with
  | .ok outcome => pure outcome
  | .error err => throw (IO.userError ("OWN9: route task failed: " ++ errorText err))

-- OWN9: owner-lane eager fast-path caller -- empty/no-op, zero-length vector, foreign refusal,
-- exact direct/pinned bytes and order, no-resend.
private def runOWN9 : IO UInt32 := do
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"), ("foreignSettlement", "none"),
    ("foreignCallerTid", "none"), ("foreignBodyTid", "none"), ("foreignCount", "0"),
    ("foreignNonEmptyResult", "none"), ("foreignNonEmptyErrKind", "none"),
    ("foreignNonEmptyDetailLen", "0"),
    ("foreignEmptyByteResult", "none"), ("foreignEmptyByteErrKind", "none"),
    ("foreignEmptyByteDetailLen", "0"),
    ("foreignVectoredResult", "none"), ("foreignVectoredErrKind", "none"),
    ("foreignVectoredDetailLen", "0"),
    ("foreignEmptyChunksResult", "none"), ("foreignEmptyChunksErrKind", "none"),
    ("foreignEmptyChunksDetailLen", "0"),
    ("zeroChunkResult", "none"), ("zeroChunkCount", "0"), ("zeroChunkContTid", "none"),
    ("emptyByteResult", "none"), ("emptyByteCount", "0"), ("emptyByteContTid", "none"),
    ("directSendResult", "none"), ("directSendCount", "0"), ("directSendContTid", "none"),
    ("directSendHex", ""), ("directSendLen", "0"),
    ("directSendAllResult", "none"), ("directSendAllCount", "0"),
    ("directSendAllContTid", "none"), ("directSendAllHex", ""), ("directSendAllLen", "0"),
    ("pinnedSendResult", "none"), ("pinnedSendCount", "0"), ("pinnedSendContTid", "none"),
    ("pinnedSendHex", ""), ("pinnedSendLen", "0"),
    ("pinnedSendAllResult", "none"), ("pinnedSendAllCount", "0"),
    ("pinnedSendAllContTid", "none"), ("pinnedSendAllHex", ""), ("pinnedSendAllLen", "0"),
    ("peerHex", ""), ("peerLen", "0"), ("peerEof", "0"),
    ("directSendCountAfterLater", "0"), ("directSendAllCountAfterLater", "0"),
    ("pinnedSendCountAfterLater", "0"), ("pinnedSendAllCountAfterLater", "0"),
    ("done", "1")]
  do
    let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let pcReady ← Event.new
    let foreignDone ← Event.new
    let ownerDone ← Event.new
    let pDirect := "owner9-direct\n".toUTF8
    let pDirectA := "owner9-da\n".toUTF8
    let pDirectB := "owner9-db\n".toUTF8
    let pPinned := "owner9-pinned\n".toUTF8
    let pPinnedA := "owner9-pa\n".toUTF8
    let pPinnedB := "owner9-pb\n".toUTF8
    let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        pcCell.atomically do set (some pc)
        Event.signal pcReady
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait foreignDone)
      let rZero ← Runtime.PinnedConn.sendAllOnDeliverRoute pc #[ByteArray.empty]
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "zeroChunk" rZero
        let _ ← bump rec "zeroChunkCount" 1
        let t ← tidNow
        Rec.put rec "zeroChunkContTid" (toString t)
        pure ())
      let rEmpty ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "emptyByte" rEmpty
        let _ ← bump rec "emptyByteCount" 1
        let t ← tidNow
        Rec.put rec "emptyByteContTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "directSendHex" (hexBytes pDirect)
        Rec.put rec "directSendLen" (toString pDirect.size)
        pure ())
      let rDirect ← Runtime.PinnedConn.sendOnDeliverRoute pc pDirect
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "directSend" rDirect
        let _ ← bump rec "directSendCount" 1
        let t ← tidNow
        Rec.put rec "directSendContTid" (toString t)
        pure ())
      let directChunks : Array ByteArray := #[pDirectA, ByteArray.empty, pDirectB]
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let all := concatChunks directChunks
        Rec.put rec "directSendAllHex" (hexBytes all)
        Rec.put rec "directSendAllLen" (toString all.size)
        pure ())
      let rDirectAll ← Runtime.PinnedConn.sendAllOnDeliverRoute pc directChunks
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "directSendAll" rDirectAll
        let _ ← bump rec "directSendAllCount" 1
        let t ← tidNow
        Rec.put rec "directSendAllContTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "pinnedSendHex" (hexBytes pPinned)
        Rec.put rec "pinnedSendLen" (toString pPinned.size)
        pure ())
      let _ ← Runtime.PinnedConn.send pc pPinned
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "pinnedSendResult" "ok"
        let _ ← bump rec "pinnedSendCount" 1
        let t ← tidNow
        Rec.put rec "pinnedSendContTid" (toString t)
        pure ())
      let pinnedChunks : Array ByteArray := #[pPinnedA, ByteArray.empty, pPinnedB]
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let all := concatChunks pinnedChunks
        Rec.put rec "pinnedSendAllHex" (hexBytes all)
        Rec.put rec "pinnedSendAllLen" (toString all.size)
        pure ())
      let _ ← Runtime.PinnedConn.sendAll pc pinnedChunks
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "pinnedSendAllResult" "ok"
        let _ ← bump rec "pinnedSendAllCount" 1
        let t ← tidNow
        Rec.put rec "pinnedSendAllContTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
      let _ ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "directSendCountAfterLater" (← Rec.finding rec "directSendCount")
        Rec.put rec "directSendAllCountAfterLater" (← Rec.finding rec "directSendAllCount")
        Rec.put rec "pinnedSendCountAfterLater" (← Rec.finding rec "pinnedSendCount")
        Rec.put rec "pinnedSendAllCountAfterLater" (← Rec.finding rec "pinnedSendAllCount")
        Event.signal ownerDone
        pure ())
      pure ()
    let route ← startRoute e1 ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN9: peer connect failed")
    Event.wait pcReady
    let some pc ← pcCell.atomically do pure (← get)
      | throw (IO.userError "OWN9: handler recorded no PinnedConn")
    let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let foreignCaller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "foreignCallerTid" (toString ctid))
      let foreignBody : Runtime.Pinned Unit := do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let t ← tidNow
          Rec.put rec "foreignBodyTid" (toString t)
          pure ())
        let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc "OWN9-foreign".toUTF8
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignNonEmpty" r1
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r2 ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignEmptyByte" r2
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r3 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc #["OWN9-foreign-vec".toUTF8]
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignVectored" r3
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r4 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignEmptyChunks" r4
          let _ ← bump rec "foreignCount" 1
          pure ())
        pure ()
      let started ← Runtime.Pinned.start e2 foreignBody
      match started with
      | .error _ =>
          LeanIn.Task.Async.ofIO (Rec.put rec "foreignSettlement" "refused")
      | .ok h =>
          let s ← Runtime.PinnedEntry.await h
          LeanIn.Task.Async.ofIO (Rec.put rec "foreignSettlement" (settleText s))
      pure ()
    Runtime.runFresh e2 foreignCaller
    Event.signal foreignDone
    Event.wait ownerDone
    Sched.Executor.stop e1
    let routeOutcome ← finishRouteTask route
    match routeOutcome with
    | .ok () => pure ()
    | .error e => throw (IO.userError s!"OWN9: route failed: {errorText e}")
    let ph ← peerReadAllHex slot 256
    let eof ← peerLastEof slot
    Rec.put rec "peerHex" ph
    Rec.put rec "peerLen" (toString (peerHexLen ph))
    Rec.put rec "peerEof" (toString eof.toNat)
    let _ ← peerClose slot
    let m0 ← readMetric0 e1
    Rec.put rec "metric0Tid" (optNatText m0)
  emitRecord rec "OWN9" [
    "ownerTid", "metric0Tid", "foreignSettlement", "foreignCallerTid", "foreignBodyTid",
    "foreignCount", "foreignNonEmptyResult", "foreignNonEmptyErrKind",
    "foreignNonEmptyDetailLen", "foreignEmptyByteResult", "foreignEmptyByteErrKind",
    "foreignEmptyByteDetailLen", "foreignVectoredResult", "foreignVectoredErrKind",
    "foreignVectoredDetailLen", "foreignEmptyChunksResult", "foreignEmptyChunksErrKind",
    "foreignEmptyChunksDetailLen", "zeroChunkResult", "zeroChunkCount",
    "zeroChunkContTid", "emptyByteResult", "emptyByteCount", "emptyByteContTid",
    "directSendResult", "directSendCount", "directSendContTid", "directSendHex",
    "directSendLen", "directSendAllResult", "directSendAllCount",
    "directSendAllContTid", "directSendAllHex", "directSendAllLen",
    "pinnedSendResult", "pinnedSendCount", "pinnedSendContTid", "pinnedSendHex",
    "pinnedSendLen", "pinnedSendAllResult", "pinnedSendAllCount",
    "pinnedSendAllContTid", "pinnedSendAllHex", "pinnedSendAllLen",
    "peerHex", "peerLen", "peerEof", "directSendCountAfterLater",
    "directSendAllCountAfterLater", "pinnedSendCountAfterLater",
    "pinnedSendAllCountAfterLater", "done"]
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN9"] => runOWN9
  | _ =>
      IO.eprintln "usage: OWN9"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
