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
  | .ok () => "OWN10-stop:ok"
  | .error e => "OWN10-stop:err:" ++ netTag e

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
        throw (IO.userError "OWN10: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN10: route published no port")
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
  | .error err => throw (IO.userError ("OWN10: route task failed: " ++ errorText err))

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

-- OWN10: concurrent close/stop/cancel, refused foreign lane, no-resend, zero-length chunks,
-- accepted partial-prefix write residual.
private def runOWN10 : IO UInt32 := do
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
    ("vecResult", "none"), ("vecCount", "0"), ("vecContTid", "none"),
    ("vecSentHex", ""), ("vecSentLen", "0"), ("vecPeerHex", ""), ("vecPeerLen", "0"),
    ("vecPeerEof", "0"), ("vecCountAfterLater", "0"),
    ("closeCallerTid", "none"), ("closeOwnerTid", "none"),
    ("closeResult", "none"), ("closeErrKind", "none"), ("closeDetailLen", "0"),
    ("closeAllResult", "none"), ("closeAllErrKind", "none"), ("closeAllDetailLen", "0"),
    ("closeEmptyByteResult", "none"), ("closeEmptyChunksResult", "none"),
    ("closePeerHex", ""), ("closePeerLen", "0"), ("closePeerEof", "0"),
    ("stopOwnerTid", "none"), ("stopMetricTid", "none"), ("stopSendStarted", "0"),
    ("stopFence", "0"), ("stopRouteKind", "none"), ("stopRouteText", ""),
    ("cancelOwnerTid", "none"), ("cancelMetricTid", "none"),
    ("cancelResult", "none"), ("cancelErrKind", "none"), ("cancelDetailLen", "0"),
    ("cancelCount", "0"), ("cancelContTid", "none"),
    ("cancelSentLen", "0"), ("cancelSentHeadHex", ""), ("cancelSentTailHex", ""),
    ("cancelSentUniform", "0"),
    ("cancelPeerLen", "0"), ("cancelPeerHeadHex", ""), ("cancelPeerTailHex", ""),
    ("cancelPeerUniform", "0"),
    ("cancelParentResume", "0"), ("cancelParentResumeTid", "none"),
    ("cancelLateFence", "0"), ("cancelCountFinal", "0"), ("cancelDone", "0"),
    ("done", "1")]
  -- Episode A: foreign refusal, empty/zero-length, exact vector/order, no-resend.
  do
    let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let pcReady ← Event.new
    let foreignDone ← Event.new
    let ownerDone ← Event.new
    let payload1 := "OWN10-zero\n".toUTF8
    let vecChunks : Array ByteArray :=
      #["OWN10-va\n".toUTF8, ByteArray.empty, "OWN10-vb\n".toUTF8]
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
        let combined := payload1 ++ concatChunks vecChunks
        Rec.put rec "vecSentHex" (hexBytes combined)
        Rec.put rec "vecSentLen" (toString combined.size)
        pure ())
      let _ ← Runtime.PinnedConn.sendOnDeliverRoute pc payload1
      let rVec ← Runtime.PinnedConn.sendAllOnDeliverRoute pc vecChunks
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordResultOnly rec "vec" rVec
        let _ ← bump rec "vecCount" 1
        let t ← tidNow
        Rec.put rec "vecContTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
      let _ ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "vecCountAfterLater" (← Rec.finding rec "vecCount")
        Event.signal ownerDone
        pure ())
      pure ()
    let route ← startRoute e1 ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN10: peer connect failed")
    Event.wait pcReady
    let some pc ← pcCell.atomically do pure (← get)
      | throw (IO.userError "OWN10: handler recorded no PinnedConn")
    let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let foreignCaller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "foreignCallerTid" (toString ctid))
      let foreignBody : Runtime.Pinned Unit := do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let t ← tidNow
          Rec.put rec "foreignBodyTid" (toString t)
          pure ())
        let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc "OWN10-foreign".toUTF8
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignNonEmpty" r1
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r2 ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "foreignEmptyByte" r2
          let _ ← bump rec "foreignCount" 1
          pure ())
        let r3 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc #["OWN10-foreign-vec".toUTF8]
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
    | .error e => throw (IO.userError s!"OWN10: episode A route failed: {errorText e}")
    let ph ← peerReadAllHex slot 256
    let eof ← peerLastEof slot
    Rec.put rec "vecPeerHex" ph
    Rec.put rec "vecPeerLen" (toString (peerHexLen ph))
    Rec.put rec "vecPeerEof" (toString eof.toNat)
    let _ ← peerClose slot
    let m0 ← readMetric0 e1
    Rec.put rec "metric0Tid" (optNatText m0)
  -- Episode B: explicit close then non-empty refusals and empty no-ops.
  do
    let port ← peerStart
    if port == 0 then throw (IO.userError "OWN10: peer listener did not bind")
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
          let r1 ← Runtime.PinnedConn.sendOnDeliverRoute pc "OWN10-close-byte\n".toUTF8
          let r2 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc
            #["OWN10-close-a\n".toUTF8, "OWN10-close-b\n".toUTF8]
          let r3 ← Runtime.PinnedConn.sendOnDeliverRoute pc ByteArray.empty
          let r4 ← Runtime.PinnedConn.sendAllOnDeliverRoute pc (#[] : Array ByteArray)
          pure (.ok (r1, r2, r3, r4))
      let connCell ← runConnect ec addr ctx body (fun res => do
        Rec.put rec "closeExit" (exitTag res)
        match res with
        | .ok (.done (r1, r2, r3, r4)) =>
            recordSendOutcome rec "close" r1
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
  -- Episode C: parked owner stop settles .error .closed.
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
    if slot == 0xffffffff then throw (IO.userError "OWN10: stop peer connect failed")
    Event.wait startedEv
    let _ ← match (← Sched.Executor.tryPushPinnedRaw es 0
        (LeanIn.Task.Item.ofAction (Event.signal fenceEv))) with
      | .accepted => pure ()
      | .refused => throw (IO.userError "OWN10: stop fence push refused")
    Event.wait fenceEv
    Rec.put rec "stopFence" "1"
    Sched.Executor.stop es
    let routeOutcome ← finishRouteTask route
    recordRouteOutcome rec "stopRoute" routeOutcome
    let _ ← peerClose slot
    let m0 ← readMetric0 es
    Rec.put rec "stopMetricTid" (optNatText m0)
  -- Episode D: accepted partial-prefix write, child cancellation, non-recall, late inertness.
  do
    let en ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let gateCell ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let gateFence ← Event.new
    let resumeCell1 ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let resumeCell2 ← Std.Mutex.new
      (none : Option (Runtime.PinnedConn.LeafResult Unit → IO Unit))
    let cancelChildDone ← Event.new
    let cancelReady ← Event.new
    let cancelDone ← Event.new
    let cancelLateFence ← Event.new
    let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "cancelOwnerTid" (toString t)
        pure ())
      let childBody : Runtime.Pinned Unit := do
        let r ← (do
          let head := "OWN10-cancel-head-".toUTF8
          let mid : ByteArray := ByteArray.mk
            (Array.replicate (16 * 1024 * 1024) (0x63 : UInt8))
          let tail := "-OWN10-cancel-tail".toUTF8
          let chunks : Array ByteArray := #[head, ByteArray.empty, mid, ByteArray.empty, tail]
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
            Rec.put rec "cancelSentLen" (toString (chunksBytesLen chunks))
            Rec.put rec "cancelSentHeadHex" (hexBytes head)
            Rec.put rec "cancelSentTailHex" (hexBytes tail)
            Rec.put rec "cancelSentUniform" (boolBit (uniformByteArray mid 0x63))
            pure ())
          Runtime.PinnedConn.sendAllOnDeliverRoute pc chunks)
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordSendOutcome rec "cancel" r
          let _ ← bump rec "cancelCount" 1
          let t ← tidNow
          Rec.put rec "cancelContTid" (toString t)
          pure ())
        invokeResumePinned resumeCell1 "OWN10 cancel first"
        pure ()
      let child ← Runtime.Pinned.spawn childBody
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let fence := LeanIn.Task.Item.ofAction (Event.signal gateFence)
        match ← Sched.Executor.tryPushPinnedRaw en 0 fence with
        | .accepted => pure ()
        | .refused => throw (IO.userError "OWN10: gate fence push refused"))
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        gateCell.atomically do set (some resume))
      let _ ← Runtime.Pinned.cancel child (IO.userError "own10-cancel")
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume =>
        resumeCell1.atomically do set (some resume))
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "cancelParentResume" "1"
        let t ← tidNow
        Rec.put rec "cancelParentResumeTid" (toString t)
        Event.signal cancelChildDone
        pure ())
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        resumeCell2.atomically do set (some resume)
        Event.signal cancelReady)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "cancelCountFinal" (← Rec.finding rec "cancelCount")
        Rec.put rec "cancelDone" "1"
        Event.signal cancelDone
        pure ())
      pure ()
    let route ← startRoute en ownerBody
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN10: cancel peer connect failed")
    Event.wait gateFence
    invokeResume gateCell "OWN10 gate"
    Event.wait cancelChildDone
    Event.wait cancelReady
    let peerHex ← peerReadAllHex slot 16777252
    let (peerLen, peerHead, peerTail, peerUni) :=
      analyzePeerHex peerHex 18 (16 * 1024 * 1024) 18 (0x63 : UInt8)
    Rec.put rec "cancelPeerLen" (toString peerLen)
    Rec.put rec "cancelPeerHeadHex" peerHead
    Rec.put rec "cancelPeerTailHex" peerTail
    Rec.put rec "cancelPeerUniform" (boolBit peerUni)
    let _ ← match (← Sched.Executor.tryPushPinnedRaw en 0
        (LeanIn.Task.Item.ofAction (Event.signal cancelLateFence))) with
      | .accepted => pure ()
      | .refused => throw (IO.userError "OWN10: cancel late fence push refused")
    Event.wait cancelLateFence
    Rec.put rec "cancelLateFence" "1"
    invokeResume resumeCell2 "OWN10 cancel second"
    Event.wait cancelDone
    let _ ← peerClose slot
    Sched.Executor.stop en
    let routeOutcome ← finishRouteTask route
    match routeOutcome with
    | .ok () => pure ()
    | .error e => throw (IO.userError s!"OWN10: cancel route failed: {errorText e}")
    let m0 ← readMetric0 en
    Rec.put rec "cancelMetricTid" (optNatText m0)
  emitRecord rec "OWN10" [
    "ownerTid", "metric0Tid", "foreignSettlement", "foreignCallerTid",
    "foreignBodyTid", "foreignCount", "foreignNonEmptyResult",
    "foreignNonEmptyErrKind", "foreignNonEmptyDetailLen",
    "foreignEmptyByteResult", "foreignEmptyByteErrKind",
    "foreignEmptyByteDetailLen", "foreignVectoredResult",
    "foreignVectoredErrKind", "foreignVectoredDetailLen",
    "foreignEmptyChunksResult", "foreignEmptyChunksErrKind",
    "foreignEmptyChunksDetailLen", "zeroChunkResult", "zeroChunkCount",
    "zeroChunkContTid", "emptyByteResult", "emptyByteCount", "emptyByteContTid",
    "vecResult", "vecCount", "vecContTid", "vecSentHex", "vecSentLen",
    "vecPeerHex", "vecPeerLen", "vecPeerEof", "vecCountAfterLater",
    "closeCallerTid", "closeOwnerTid", "closeResult", "closeErrKind",
    "closeDetailLen", "closeAllResult", "closeAllErrKind", "closeAllDetailLen",
    "closeEmptyByteResult", "closeEmptyChunksResult", "closePeerHex",
    "closePeerLen", "closePeerEof", "stopOwnerTid", "stopMetricTid",
    "stopSendStarted", "stopFence", "stopRouteKind", "stopRouteText",
    "cancelOwnerTid", "cancelMetricTid", "cancelResult", "cancelErrKind",
    "cancelDetailLen", "cancelCount", "cancelContTid", "cancelSentLen",
    "cancelSentHeadHex", "cancelSentTailHex", "cancelSentUniform",
    "cancelPeerLen", "cancelPeerHeadHex", "cancelPeerTailHex",
    "cancelPeerUniform", "cancelParentResume", "cancelParentResumeTid",
    "cancelLateFence", "cancelCountFinal", "cancelDone", "done"]
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN10"] => runOWN10
  | _ =>
      IO.eprintln "usage: OWN10"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
