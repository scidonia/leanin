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
@[extern "ol_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "ol_peer_shutdown"] opaque peerShutdown (slot : UInt32) : IO UInt32
@[extern "ol_peer_abort"] opaque peerAbort (slot : UInt32) : IO UInt32
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32
@[extern "ol_peer_read_all_hex"] opaque peerReadAllHex (slot : UInt32) (cap : UInt32) : IO String
@[extern "ol_peer_last_eof"] opaque peerLastEof (slot : UInt32) : IO UInt32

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

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def boolBit (b : Bool) : String := if b then "1" else "0"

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

private def stopClassification : SendOutcome → String
  | .ok () => "OWN6-stop:ok"
  | .error e => "OWN6-stop:err:" ++ netTag e

private def concatChunks (chunks : Array ByteArray) : ByteArray :=
  chunks.foldl (fun (acc : ByteArray) (c : ByteArray) => acc ++ c) ByteArray.empty

private def chunksBytesLen (chunks : Array ByteArray) : Nat :=
  chunks.foldl (fun n (c : ByteArray) => n + c.size) 0

private partial def uniformFrom (ba : ByteArray) (b : UInt8) (i : Nat) : Bool :=
  if i >= ba.size then true
  else if ba.get! i != b then false
  else uniformFrom ba b (i + 1)

private def uniformByteArray (ba : ByteArray) (b : UInt8) : Bool :=
  uniformFrom ba b 0

private partial def hexUniformFrom (hb : ByteArray) (hi lo : UInt8) (i : Nat) (stop : Nat) : Bool :=
  if i >= stop then true
  else if hb.get! i != hi || hb.get! (i + 1) != lo then false
  else hexUniformFrom hb hi lo (i + 2) stop

private def hexUniformRange (hb : ByteArray) (startByte midLen : Nat) (b : UInt8) : Bool :=
  let hiDigit := b.toNat / 16
  let loDigit := b.toNat % 16
  let hi : UInt8 := UInt8.ofNat (if hiDigit < 10 then 48 + hiDigit else 87 + hiDigit)
  let lo : UInt8 := UInt8.ofNat (if loDigit < 10 then 48 + loDigit else 87 + loDigit)
  hexUniformFrom hb hi lo (2 * startByte) (2 * (startByte + midLen))

private def hexSliceString (hb : ByteArray) (start count : Nat) : String :=
  String.fromUTF8! (hb.extract start (start + count))

private def analyzePeerHex (hex : String) (headLen midLen tailLen : Nat) (b : UInt8) :
    Nat × String × String × Bool :=
  let hb := hex.toUTF8
  let totalBytes := hb.size / 2
  let headHex := hexSliceString hb 0 (2 * headLen)
  let tailHex := hexSliceString hb (hb.size - 2 * tailLen) (2 * tailLen)
  let uniform := hexUniformRange hb headLen midLen b
  (totalBytes, headHex, tailHex, uniform)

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
        throw (IO.userError "OWN5: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN5: route published no port")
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
  | .error err => throw (IO.userError ("OWN5: route task failed: " ++ errorText err))

private def recordRouteOutcome (rec : Rec) (pfx : String) (outcome : Except IO.Error Unit) : IO Unit := do
  match outcome with
  | .ok () =>
      Rec.put rec (pfx ++ "Kind") "none"
      Rec.put rec (pfx ++ "Text") ""
  | .error e =>
      Rec.put rec (pfx ++ "Kind") (errorKind e)
      Rec.put rec (pfx ++ "Text") (errorText e)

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

private abbrev ConnResult (α : Type) : Type :=
  Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private def runConnect {α : Type}
    (e : Sched.Executor LeanIn.Task.Item 256)
    (addr : Std.Net.SocketAddress)
    (ctx : LeanIn.Task.Ctx)
    (body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α))
    (onResult : ConnResult α → IO Unit) :
    LeanIn.Task.Async (LeanIn.Task.Join (ConnResult α)) := do
  let cell ← LeanIn.Task.Join.new
  (Runtime.connectPinned e addr (5000 : UInt32) body).step
    (fun res _ => do
      onResult res
      let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
      pure ())
    ctx
  pure cell

private def exitTag {α : Type} (r : ConnResult α) : String :=
  match r with
  | .ok (.done _) => "done"
  | .ok (.lost _) => "lost"
  | .error _      => "refused"

private def invokeResume
    (cell : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit)))
    (what : String) : IO Unit := do
  let some resume ← cell.atomically do pure (← get)
    | throw (IO.userError s!"{what}: no stored awaitLeaf resume")
  resume (.value ())

private def invokeResumePinned
    (cell : Std.Mutex (Option (Runtime.PinnedConn.LeafResult Unit → IO Unit)))
    (what : String) : Runtime.Pinned Unit := do
  let resume? ← Runtime.PinnedConn.liftIO
    (α := Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    (cell.atomically do pure (← get))
  match resume? with
  | some resume => Runtime.PinnedConn.liftIO (α := Unit) (resume (.value ()))
  | none => throw (IO.userError s!"{what}: no stored awaitLeaf resume")

-- OWN5: direct owner-lane send/sendAll affinity, empty no-op, foreign refusal, exact bytes/order.
private def runOWN5 : IO UInt32 := do
  let rec ← Rec.new [
    ("emptyCallerTid", "none"), ("emptyOwnerTid", "none"),
    ("emptyByteResult", "none"), ("emptyByteCount", "0"), ("emptyByteContTid", "none"),
    ("emptyVecResult", "none"), ("emptyVecCount", "0"), ("emptyVecContTid", "none"),
    ("emptyPeerHex", ""), ("emptyPeerLen", "0"), ("emptyPeerEof", "0"), ("emptyExit", "none"),
    ("ownerTid", "none"), ("metric0Tid", "none"), ("foreignSettlement", "none"),
    ("foreignCallerTid", "none"), ("foreignBodyTid", "none"), ("foreignContTid", "none"),
    ("foreignCount", "0"),
    ("foreignNonEmptyResult", "none"), ("foreignNonEmptyErrKind", "none"),
    ("foreignNonEmptyDetailLen", "0"),
    ("foreignEmptyByteResult", "none"), ("foreignEmptyByteErrKind", "none"),
    ("foreignEmptyByteDetailLen", "0"),
    ("foreignVectoredResult", "none"), ("foreignVectoredErrKind", "none"),
    ("foreignVectoredDetailLen", "0"),
    ("foreignEmptyChunksResult", "none"), ("foreignEmptyChunksErrKind", "none"),
    ("foreignEmptyChunksDetailLen", "0"),
    ("zeroChunkResult", "none"), ("zeroChunkCount", "0"), ("zeroChunkContTid", "none"),
    ("send1Result", "none"), ("send1Count", "0"), ("send1ContTid", "none"),
    ("send1Hex", ""), ("send1Len", "0"),
    ("sendAllResult", "none"), ("sendAllCount", "0"), ("sendAllContTid", "none"),
    ("sendAllHex", ""), ("sendAllLen", "0"),
    ("ownerByteEmptyResult", "none"), ("ownerByteEmptyCount", "0"),
    ("ownerByteEmptyContTid", "none"),
    ("ownerVecEmptyResult", "none"), ("ownerVecEmptyCount", "0"),
    ("ownerVecEmptyContTid", "none"),
    ("send1CountAfterLater", "0"), ("sendAllCountAfterLater", "0"),
    ("peerHex", ""), ("peerLen", "0"), ("peerEof", "0"), ("done", "1")]
  -- Episode (a): empty-only connectPinned body.
  do
    let port ← peerStart
    if port == 0 then throw (IO.userError "OWN5: peer listener did not bind")
    let addr := Runtime.loopback port.toUInt16
    let e0 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let caller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "emptyCallerTid" (toString ctid))
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e0 ctxTok
      let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let t ← tidNow
          Rec.put rec "emptyOwnerTid" (toString t)
          pure ())
        let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordResultOnly rec "emptyByte" r1
          let _ ← bump rec "emptyByteCount" 1
          let t ← tidNow
          Rec.put rec "emptyByteContTid" (toString t)
          pure ())
        let r2 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordResultOnly rec "emptyVec" r2
          let _ ← bump rec "emptyVecCount" 1
          let t ← tidNow
          Rec.put rec "emptyVecContTid" (toString t)
          pure ())
        pure (.ok ())
      let connCell ← runConnect e0 addr ctx body
        (fun res => Rec.put rec "emptyExit" (exitTag res))
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (Sched.Executor.stop e0)
      pure ()
    Runtime.runFresh e0 caller
    let ph ← peerReadAllHex 0 64
    let eof ← peerLastEof 0
    Rec.put rec "emptyPeerHex" ph
    Rec.put rec "emptyPeerLen" (toString (peerHexLen ph))
    Rec.put rec "emptyPeerEof" (toString eof.toNat)
    let _ ← peerClose 0
  -- Episode (b): served route handler with foreign-lane refusal and owner-lane sends.
  do
    let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let pcReady ← Event.new
    let foreignDone ← Event.new
    let ownerDone ← Event.new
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
      let p1 := "own5-a-".toUTF8
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "send1Hex" (hexBytes p1)
        Rec.put rec "send1Len" (toString p1.size)
        pure ())
      let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc p1
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "send1" r1
        let _ ← bump rec "send1Count" 1
        let t ← tidNow
        Rec.put rec "send1ContTid" (toString t)
        pure ())
      let chunks : Array ByteArray := #["own5-b-".toUTF8, ByteArray.empty, "own5-c".toUTF8]
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let all := concatChunks chunks
        Rec.put rec "sendAllHex" (hexBytes all)
        Rec.put rec "sendAllLen" (toString all.size)
        pure ())
      let rAll ← Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "sendAll" rAll
        let _ ← bump rec "sendAllCount" 1
        let t ← tidNow
        Rec.put rec "sendAllContTid" (toString t)
        pure ())
      let rEB ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "ownerByteEmpty" rEB
        let _ ← bump rec "ownerByteEmptyCount" 1
        let t ← tidNow
        Rec.put rec "ownerByteEmptyContTid" (toString t)
        pure ())
      let rEV ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "ownerVecEmpty" rEV
        let _ ← bump rec "ownerVecEmptyCount" 1
        let t ← tidNow
        Rec.put rec "ownerVecEmptyContTid" (toString t)
        Rec.put rec "send1CountAfterLater" (← Rec.finding rec "send1Count")
        Rec.put rec "sendAllCountAfterLater" (← Rec.finding rec "sendAllCount")
        Event.signal ownerDone
        pure ())
      pure ()
    let route ← startRoute e1 ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN5: peer connect failed")
    Event.wait pcReady
    let some pc ← pcCell.atomically do pure (← get)
      | throw (IO.userError "OWN5: handler recorded no PinnedConn")
    let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let foreignCaller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "foreignCallerTid" (toString ctid))
      let foreignBody : Runtime.Pinned Unit := do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let t ← tidNow
          Rec.put rec "foreignBodyTid" (toString t)
          pure ())
        let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc "own5-forbidden".toUTF8
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignNonEmpty" r1
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r2 ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignEmptyByte" r2
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r3 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc #["own5-forbidden-vec".toUTF8]
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignVectored" r3
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r4 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignEmptyChunks" r4
          let _ ← bump rec "foreignCount" 1
          let t ← tidNow
          Rec.put rec "foreignContTid" (toString t)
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
    | .error e => throw (IO.userError s!"OWN5: route failed: {errorText e}")
    let ph ← peerReadAllHex slot 64
    let eof ← peerLastEof slot
    Rec.put rec "peerHex" ph
    Rec.put rec "peerLen" (toString (peerHexLen ph))
    Rec.put rec "peerEof" (toString eof.toNat)
    let _ ← peerClose slot
    let m0 ← readMetric0 e1
    Rec.put rec "metric0Tid" (optNatText m0)
  emitRecord rec "OWN5" [
    "emptyCallerTid", "emptyOwnerTid", "emptyByteResult", "emptyByteCount",
    "emptyByteContTid", "emptyVecResult", "emptyVecCount", "emptyVecContTid",
    "emptyPeerHex", "emptyPeerLen", "emptyPeerEof", "emptyExit",
    "ownerTid", "metric0Tid", "foreignSettlement", "foreignCallerTid",
    "foreignBodyTid", "foreignContTid", "foreignCount", "foreignNonEmptyResult",
    "foreignNonEmptyErrKind", "foreignNonEmptyDetailLen", "foreignEmptyByteResult",
    "foreignEmptyByteErrKind", "foreignEmptyByteDetailLen", "foreignVectoredResult",
    "foreignVectoredErrKind", "foreignVectoredDetailLen", "foreignEmptyChunksResult",
    "foreignEmptyChunksErrKind", "foreignEmptyChunksDetailLen", "zeroChunkResult",
    "zeroChunkCount", "zeroChunkContTid", "send1Result", "send1Count", "send1ContTid",
    "send1Hex", "send1Len", "sendAllResult", "sendAllCount", "sendAllContTid",
    "sendAllHex", "sendAllLen", "ownerByteEmptyResult", "ownerByteEmptyCount",
    "ownerByteEmptyContTid", "ownerVecEmptyResult", "ownerVecEmptyCount",
    "ownerVecEmptyContTid", "send1CountAfterLater", "sendAllCountAfterLater",
    "peerHex", "peerLen", "peerEof", "done"]
  pure 0

-- OWN6: explicit close, parked owner stop, child cancellation parked and ready.
private def runOWN6 : IO UInt32 := do
  let rec ← Rec.new [
    ("closeCallerTid", "none"), ("closeOwnerTid", "none"), ("closeExit", "none"),
    ("closeByteResult", "none"), ("closeByteErrKind", "none"), ("closeByteDetailLen", "0"),
    ("closeAllResult", "none"), ("closeAllErrKind", "none"), ("closeAllDetailLen", "0"),
    ("closeEmptyByteResult", "none"), ("closeEmptyChunksResult", "none"),
    ("closePeerHex", ""), ("closePeerLen", "0"), ("closePeerEof", "0"),
    ("stopOwnerTid", "none"), ("stopMetricTid", "none"), ("stopSendStarted", "0"),
    ("stopFence", "0"), ("stopRouteKind", "none"), ("stopRouteText", ""),
    ("cancelOwnerTid", "none"), ("cancelMetricTid", "none"),
    ("cancelParkedResult", "none"), ("cancelParkedErrKind", "none"),
    ("cancelParkedDetailLen", "0"), ("cancelParkedCount", "0"),
    ("cancelParkedContTid", "none"),
    ("cancelReadyResult", "none"), ("cancelReadyErrKind", "none"),
    ("cancelReadyDetailLen", "0"), ("cancelReadyCount", "0"),
    ("cancelReadyContTid", "none"),
    ("cancelParentResume", "0"), ("cancelParentResumeTid", "none"),
    ("cancelParkedCountAfterReady", "0"), ("cancelParkedCountFinal", "0"),
    ("cancelReadyCountFinal", "0"), ("cancelDone", "0"), ("done", "1")]
  -- Episode (a): explicit close then non-empty refusals and empty no-ops.
  do
    let port ← peerStart
    if port == 0 then throw (IO.userError "OWN6: peer listener did not bind")
    let addr := Runtime.loopback port.toUInt16
    let ec ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let caller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "closeCallerTid" (toString ctid))
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx ec ctxTok
      let body : Runtime.PinnedConn → Runtime.Pinned
          (Except IO.Error (SendOutcome × SendOutcome × SendOutcome × SendOutcome)) :=
        fun pc => do
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
            let t ← tidNow
            Rec.put rec "closeOwnerTid" (toString t)
            pure ())
          let _ ← Runtime.PinnedConn.close pc
          let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc "own6-close".toUTF8
          let r2 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc
            #["own6-close-a".toUTF8, "own6-close-b".toUTF8]
          let r3 ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
          let r4 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
          pure (.ok (r1, r2, r3, r4))
      let connCell ← runConnect ec addr ctx body (fun res => do
        Rec.put rec "closeExit" (exitTag res)
        match res with
        | .ok (.done (r1, r2, r3, r4)) =>
            recordSendOutcome rec "closeByte" r1
            recordSendOutcome rec "closeAll" r2
            recordResultOnly rec "closeEmptyByte" r3
            recordResultOnly rec "closeEmptyChunks" r4
        | _ => pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (Sched.Executor.stop ec)
      pure ()
    Runtime.runFresh ec caller
    let ph ← peerReadAllHex 0 64
    let eof ← peerLastEof 0
    Rec.put rec "closePeerHex" ph
    Rec.put rec "closePeerLen" (toString (peerHexLen ph))
    Rec.put rec "closePeerEof" (toString eof.toNat)
    let _ ← peerClose 0
  -- Episode (b): parked owner stop settles .error .closed.
  do
    let es ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let startedEv ← Event.new
    let fenceEv ← Event.new
    let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "stopOwnerTid" (toString t)
        Rec.put rec "stopSendStarted" "1"
        Event.signal startedEv
        pure ())
      let large : ByteArray := ByteArray.mk (Array.replicate (16 * 1024 * 1024) (0x61 : UInt8))
      let outcome ← Runtime.PinnedConn.sendOnDeliverRoute pc large
      throw (IO.userError (stopClassification outcome))
    let route ← startRoute es ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN6: stop peer connect failed")
    Event.wait startedEv
    let _ ← match (← Sched.Executor.tryPushPinnedRaw es 0
        (LeanIn.Task.Item.ofAction (Event.signal fenceEv))) with
      | .accepted => pure ()
      | .refused => throw (IO.userError "OWN6: stop fence push refused")
    Event.wait fenceEv
    Rec.put rec "stopFence" "1"
    Sched.Executor.stop es
    let routeOutcome ← finishRouteTask route
    recordRouteOutcome rec "stopRoute" routeOutcome
    let _ ← peerClose slot
    let m0 ← readMetric0 es
    Rec.put rec "stopMetricTid" (optNatText m0)
  -- Episode (c): spawned child's parked write cancelled, ready second call cancelled.
  do
    let ek ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let gateCell ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let gateFence ← Event.new
    let resumeCell ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let cancelDone ← Event.new
    let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "cancelOwnerTid" (toString t)
        pure ())
      let childBody : Runtime.Pinned Unit := do
        let large : ByteArray := ByteArray.mk
          (Array.replicate (16 * 1024 * 1024) (0x61 : UInt8))
        let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc large
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "cancelParked" r1
          let _ ← bump rec "cancelParkedCount" 1
          let t ← tidNow
          Rec.put rec "cancelParkedContTid" (toString t)
          pure ())
        let r2 ← Runtime.PinnedConn.sendOnDeliverRoute pc "own6-ready-cancel".toUTF8
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "cancelReady" r2
          let _ ← bump rec "cancelReadyCount" 1
          let t ← tidNow
          Rec.put rec "cancelReadyContTid" (toString t)
          Rec.put rec "cancelParkedCountAfterReady" (← Rec.finding rec "cancelParkedCount")
          pure ())
        invokeResumePinned resumeCell "OWN6 cancel"
        pure ()
      let child ← Runtime.Pinned.spawn childBody
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let fence := LeanIn.Task.Item.ofAction (Event.signal gateFence)
        match ← Sched.Executor.tryPushPinnedRaw ek 0 fence with
        | .accepted => pure ()
        | .refused => throw (IO.userError "OWN6: gate fence push refused"))
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        gateCell.atomically do set (some resume))
      let _ ← Runtime.Pinned.cancel child (IO.userError "own6-cancel")
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        resumeCell.atomically do set (some resume))
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "cancelParentResume" "1"
        let t ← tidNow
        Rec.put rec "cancelParentResumeTid" (toString t)
        Rec.put rec "cancelParkedCountFinal" (← Rec.finding rec "cancelParkedCount")
        Rec.put rec "cancelReadyCountFinal" (← Rec.finding rec "cancelReadyCount")
        Rec.put rec "cancelDone" "1"
        Event.signal cancelDone
        pure ())
      pure ()
    let route ← startRoute ek ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN6: cancel peer connect failed")
    Event.wait gateFence
    invokeResume gateCell "OWN6 gate"
    Event.wait cancelDone
    let _ ← peerClose slot
    Sched.Executor.stop ek
    let routeOutcome ← finishRouteTask route
    match routeOutcome with
    | .ok () => pure ()
    | .error e => throw (IO.userError s!"OWN6: cancel route failed: {errorText e}")
    let m0 ← readMetric0 ek
    Rec.put rec "cancelMetricTid" (optNatText m0)
  emitRecord rec "OWN6" [
    "closeCallerTid", "closeOwnerTid", "closeExit", "closeByteResult",
    "closeByteErrKind", "closeByteDetailLen", "closeAllResult", "closeAllErrKind",
    "closeAllDetailLen", "closeEmptyByteResult", "closeEmptyChunksResult",
    "closePeerHex", "closePeerLen", "closePeerEof", "stopOwnerTid", "stopMetricTid",
    "stopSendStarted", "stopFence", "stopRouteKind", "stopRouteText",
    "cancelOwnerTid", "cancelMetricTid", "cancelParkedResult", "cancelParkedErrKind",
    "cancelParkedDetailLen", "cancelParkedCount", "cancelParkedContTid",
    "cancelReadyResult", "cancelReadyErrKind", "cancelReadyDetailLen",
    "cancelReadyCount", "cancelReadyContTid", "cancelParentResume",
    "cancelParentResumeTid", "cancelParkedCountAfterReady", "cancelParkedCountFinal",
    "cancelReadyCountFinal", "cancelDone", "done"]
  pure 0

-- OWN7: vectored chunks exact order, chunk lifetime, withdrawn native write survival.
private def runOWN7 : IO UInt32 := do
  let rec ← Rec.new [
    ("vecCallerTid", "none"), ("vecOwnerTid", "none"), ("vecSentHex", ""),
    ("vecSentLen", "0"), ("vecResult", "none"), ("vecCount", "0"),
    ("vecContTid", "none"), ("vecPeerHex", ""), ("vecPeerLen", "0"),
    ("vecPeerEof", "0"), ("vecExit", "none"),
    ("dropOwnerTid", "none"), ("dropMetricTid", "none"), ("dropSentLen", "0"),
    ("dropSentHeadHex", ""), ("dropSentTailHex", ""), ("dropSentUniform", "0"),
    ("dropResult", "none"), ("dropCount", "0"), ("dropContTid", "none"),
    ("dropAllocRuns", "0"), ("dropPeerLen", "0"), ("dropPeerHeadHex", ""),
    ("dropPeerTailHex", ""), ("dropPeerUniform", "0"), ("dropParentResume", "0"),
    ("dropParentResumeTid", "none"), ("dropCountFinal", "0"), ("dropDone", "0"),
    ("nativeOwnerTid", "none"), ("nativeMetricTid", "none"), ("nativeSentLen", "0"),
    ("nativeSentHeadHex", ""), ("nativeSentTailHex", ""), ("nativeSentUniform", "0"),
    ("nativeResult", "none"), ("nativeErrKind", "none"), ("nativeDetailLen", "0"),
    ("nativeCount", "0"), ("nativeContTid", "none"), ("nativeParentResume", "0"),
    ("nativeParentResumeTid", "none"), ("nativePeerLen", "0"),
    ("nativePeerHeadHex", ""), ("nativePeerTailHex", ""), ("nativePeerUniform", "0"),
    ("nativeLateFence", "0"), ("nativeCountFinal", "0"), ("nativeDone", "0"),
    ("done", "1")]
  -- Episode (a): vectored normal path.
  do
    let port ← peerStart
    if port == 0 then throw (IO.userError "OWN7: peer listener did not bind")
    let addr := Runtime.loopback port.toUInt16
    let ev ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let caller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "vecCallerTid" (toString ctid))
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx ev ctxTok
      let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let t ← tidNow
          Rec.put rec "vecOwnerTid" (toString t)
          pure ())
        let chunks : Array ByteArray :=
          #["OWN7-a-".toUTF8, ByteArray.empty, "OWN7-b-".toUTF8, ByteArray.empty, "OWN7-c".toUTF8]
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let all := concatChunks chunks
          Rec.put rec "vecSentHex" (hexBytes all)
          Rec.put rec "vecSentLen" (toString all.size)
          pure ())
        let r ← Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordResultOnly rec "vec" r
          let _ ← bump rec "vecCount" 1
          let t ← tidNow
          Rec.put rec "vecContTid" (toString t)
          pure ())
        pure (.ok ())
      let connCell ← runConnect ev addr ctx body
        (fun res => Rec.put rec "vecExit" (exitTag res))
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (Sched.Executor.stop ev)
      pure ()
    Runtime.runFresh ev caller
    let ph ← peerReadAllHex 0 64
    let eof ← peerLastEof 0
    Rec.put rec "vecPeerHex" ph
    Rec.put rec "vecPeerLen" (toString (peerHexLen ph))
    Rec.put rec "vecPeerEof" (toString eof.toNat)
    let _ ← peerClose 0
  -- Episode (b): accepted vectored write with chunk lifetime and owner-lane allocation fence.
  do
    let ed ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let dropParked ← Event.new
    let dropDone ← Event.new
    let resumeCell ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "dropOwnerTid" (toString t)
        pure ())
      let childBody : Runtime.Pinned Unit := do
        let r ← (do
          let head := "OWN7-drop-head-".toUTF8
          let mid : ByteArray := ByteArray.mk
            (Array.replicate (16 * 1024 * 1024) (0x64 : UInt8))
          let tail := "-OWN7-drop-tail".toUTF8
          let chunks : Array ByteArray := #[head, ByteArray.empty, mid, ByteArray.empty, tail]
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
            Rec.put rec "dropSentLen" (toString (chunksBytesLen chunks))
            Rec.put rec "dropSentHeadHex" (hexBytes head)
            Rec.put rec "dropSentTailHex" (hexBytes tail)
            Rec.put rec "dropSentUniform" (boolBit (uniformByteArray mid 0x64))
            pure ())
          Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks)
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordResultOnly rec "drop" r
          let _ ← bump rec "dropCount" 1
          let t ← tidNow
          Rec.put rec "dropContTid" (toString t)
          pure ())
        invokeResumePinned resumeCell "OWN7 drop"
        pure ()
      let _ ← Runtime.Pinned.spawn childBody
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let fence := LeanIn.Task.Item.ofAction (do
          let a : ByteArray := ByteArray.mk (Array.replicate (4 * 1024 * 1024) (0x64 : UInt8))
          let b : ByteArray := ByteArray.mk (Array.replicate (4 * 1024 * 1024) (0x63 : UInt8))
          let _ := a.size + b.size
          let _ ← bump rec "dropAllocRuns" 1
          Event.signal dropParked
          pure ())
        match ← Sched.Executor.tryPushPinnedRaw ed 0 fence with
        | .accepted => pure ()
        | .refused => throw (IO.userError "OWN7: drop fence push refused"))
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        resumeCell.atomically do set (some resume))
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "dropParentResume" "1"
        let t ← tidNow
        Rec.put rec "dropParentResumeTid" (toString t)
        Rec.put rec "dropCountFinal" (← Rec.finding rec "dropCount")
        Rec.put rec "dropDone" "1"
        Event.signal dropDone
        pure ())
      pure ()
    let route ← startRoute ed ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN7: drop peer connect failed")
    Event.wait dropParked
    let peerHex ← peerReadAllHex slot 16777246
    let (peerLen, peerHead, peerTail, peerUni) :=
      analyzePeerHex peerHex 15 (16 * 1024 * 1024) 15 (0x64 : UInt8)
    Rec.put rec "dropPeerLen" (toString peerLen)
    Rec.put rec "dropPeerHeadHex" peerHead
    Rec.put rec "dropPeerTailHex" peerTail
    Rec.put rec "dropPeerUniform" (boolBit peerUni)
    Event.wait dropDone
    let _ ← peerClose slot
    Sched.Executor.stop ed
    let routeOutcome ← finishRouteTask route
    match routeOutcome with
    | .ok () => pure ()
    | .error e => throw (IO.userError s!"OWN7: drop route failed: {errorText e}")
    let m0 ← readMetric0 ed
    Rec.put rec "dropMetricTid" (optNatText m0)
  -- Episode (c): withdrawn/cancelled native write survival and late-completion inertness.
  do
    let en ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let gateCell ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let gateFence ← Event.new
    let resumeCell1 ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let resumeCell2 ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let nativeChildDone ← Event.new
    let nativeReady ← Event.new
    let nativeDone ← Event.new
    let nativeLateFence ← Event.new
    let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "nativeOwnerTid" (toString t)
        pure ())
      let childBody : Runtime.Pinned Unit := do
        let r ← (do
          let head := "OWN7-cancel-head-".toUTF8
          let mid : ByteArray := ByteArray.mk
            (Array.replicate (16 * 1024 * 1024) (0x63 : UInt8))
          let tail := "-OWN7-cancel-tail".toUTF8
          let chunks : Array ByteArray := #[head, ByteArray.empty, mid, ByteArray.empty, tail]
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
            Rec.put rec "nativeSentLen" (toString (chunksBytesLen chunks))
            Rec.put rec "nativeSentHeadHex" (hexBytes head)
            Rec.put rec "nativeSentTailHex" (hexBytes tail)
            Rec.put rec "nativeSentUniform" (boolBit (uniformByteArray mid 0x63))
            pure ())
          Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks)
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "native" r
          let _ ← bump rec "nativeCount" 1
          let t ← tidNow
          Rec.put rec "nativeContTid" (toString t)
          pure ())
        invokeResumePinned resumeCell1 "OWN7 native first"
        pure ()
      let child ← Runtime.Pinned.spawn childBody
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let fence := LeanIn.Task.Item.ofAction (Event.signal gateFence)
        match ← Sched.Executor.tryPushPinnedRaw en 0 fence with
        | .accepted => pure ()
        | .refused => throw (IO.userError "OWN7: gate fence push refused"))
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        gateCell.atomically do set (some resume))
      let _ ← Runtime.Pinned.cancel child (IO.userError "own7-cancel")
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        resumeCell1.atomically do set (some resume))
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "nativeParentResume" "1"
        let t ← tidNow
        Rec.put rec "nativeParentResumeTid" (toString t)
        Event.signal nativeChildDone
        pure ())
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        resumeCell2.atomically do set (some resume)
        Event.signal nativeReady)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "nativeCountFinal" (← Rec.finding rec "nativeCount")
        Rec.put rec "nativeDone" "1"
        Event.signal nativeDone
        pure ())
      pure ()
    let route ← startRoute en ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN7: native peer connect failed")
    Event.wait gateFence
    invokeResume gateCell "OWN7 gate"
    Event.wait nativeChildDone
    Event.wait nativeReady
    let peerHex ← peerReadAllHex slot 16777250
    let (peerLen, peerHead, peerTail, peerUni) :=
      analyzePeerHex peerHex 17 (16 * 1024 * 1024) 17 (0x63 : UInt8)
    Rec.put rec "nativePeerLen" (toString peerLen)
    Rec.put rec "nativePeerHeadHex" peerHead
    Rec.put rec "nativePeerTailHex" peerTail
    Rec.put rec "nativePeerUniform" (boolBit peerUni)
    let _ ← match (← Sched.Executor.tryPushPinnedRaw en 0
        (LeanIn.Task.Item.ofAction (Event.signal nativeLateFence))) with
      | .accepted => pure ()
      | .refused => throw (IO.userError "OWN7: native late fence push refused")
    Event.wait nativeLateFence
    Rec.put rec "nativeLateFence" "1"
    invokeResume resumeCell2 "OWN7 native second"
    Event.wait nativeDone
    let _ ← peerClose slot
    Sched.Executor.stop en
    let routeOutcome ← finishRouteTask route
    match routeOutcome with
    | .ok () => pure ()
    | .error e => throw (IO.userError s!"OWN7: native route failed: {errorText e}")
    let m0 ← readMetric0 en
    Rec.put rec "nativeMetricTid" (optNatText m0)
  emitRecord rec "OWN7" [
    "vecCallerTid", "vecOwnerTid", "vecSentHex", "vecSentLen", "vecResult",
    "vecCount", "vecContTid", "vecPeerHex", "vecPeerLen", "vecPeerEof", "vecExit",
    "dropOwnerTid", "dropMetricTid", "dropSentLen", "dropSentHeadHex",
    "dropSentTailHex", "dropSentUniform", "dropResult", "dropCount", "dropContTid",
    "dropAllocRuns", "dropPeerLen", "dropPeerHeadHex", "dropPeerTailHex",
    "dropPeerUniform", "dropParentResume", "dropParentResumeTid", "dropCountFinal",
    "dropDone", "nativeOwnerTid", "nativeMetricTid", "nativeSentLen",
    "nativeSentHeadHex", "nativeSentTailHex", "nativeSentUniform", "nativeResult",
    "nativeErrKind", "nativeDetailLen", "nativeCount", "nativeContTid",
    "nativeParentResume", "nativeParentResumeTid", "nativePeerLen",
    "nativePeerHeadHex", "nativePeerTailHex", "nativePeerUniform", "nativeLateFence",
    "nativeCountFinal", "nativeDone", "done"]
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN5"] => runOWN5
  | ["OWN6"] => runOWN6
  | ["OWN7"] => runOWN7
  | _ =>
      IO.eprintln "usage: OWN5|OWN6|OWN7"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
