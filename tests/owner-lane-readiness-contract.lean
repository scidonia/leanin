module

import LeanIn

/-!
# Owner-lane readiness contract driver

Standalone linked driver for `tests/owner-lane-readiness-contract.md`. Compiled from stdin by
`tests/owner-lane-readiness-contract.sh`, linked through the built tree's archives, and printing the header
`owner-lane-readiness-contract driver` plus one record or setup marker for OLR1–OLR13.
-/

open LeanIn
open LeanIn.Net
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl
open LeanIn.Sched
open LeanIn.Task

namespace OwnerLaneReadinessContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def netKind : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def netText : LeanIn.Net.Error → String
  | .connect m => oneLine m
  | .dns m => oneLine m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => oneLine m

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def errorText : IO.Error → String
  | .userError m => oneLine m
  | other => oneLine (toString other)

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def natText (n : Nat) : String := toString n

private def optText {α : Type} (f : α → String) : Option α → String
  | some v => s!"some:{f v}"
  | none => "none"

private def refusalText : OwnerArmRefusal → String
  | .noOwnerCapability op => s!"noOwnerCapability:{op}"
  | .noLaneIdentity op => s!"noLaneIdentity:{op}"
  | .ownerCapabilityMismatch op firing => s!"ownerCapabilityMismatch:{op}:{firing}"
  | .wrongLane op firing owner => s!"wrongLane:{op}:{firing}:{owner}"
  | .noOwnerRoute op => s!"noOwnerRoute:{op}"
  | .foreignSubmitted op firing owner => s!"foreignSubmitted:{op}:{firing}:{owner}"
  | .spentSubmitted op => s!"spentSubmitted:{op}"

private def readyText : OwnerReady → String
  | .work => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def connExit : Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit Unit) → String
  | .ok (.done ()) => "done"
  | .ok (.lost e) => s!"lost:{errorKind e}"
  | .error _ => "refused"

private def submitText {β : Type} : Runtime.StreamMailbox.SubmitResult β → String
  | .submitted _ => "submitted"
  | .full => "full"
  | .closed => "closed"

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def laneWorkerText : Option (Sched.Executor.OwnerToken × Nat) → String
  | some (_, w) => natText w
  | none => "none"

private def laneTokenSame {cap : Nat} (e : Runtime.Executor cap)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) : Bool :=
  match lane with
  | some (tok, _) => Sched.Executor.OwnerToken.same tok (Sched.Executor.ownerToken e)
  | none => false

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (keys : List String) : IO Rec := do
  pure { m := ← Std.Mutex.new (keys.map fun k => (k, "0")) }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  r.m.atomically do
    set ((k, oneLine v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do
    return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => pure v
  | none => throw (IO.userError s!"owner-lane-readiness-contract: record field {k} is undeclared")

private def Rec.line (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private structure Gate where
  state : Std.Mutex Bool
  cv : Std.Condvar

private def Gate.new : IO Gate := do
  pure { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Gate.signal (g : Gate) : IO Unit := do
  g.state.atomically do
    set true
    g.cv.notifyAll

private def Gate.wait (g : Gate) : IO Unit := do
  g.state.atomicallyOnce g.cv (pred := do return (← get)) (k := pure ())

private def touchMarker (dir name : String) : IO Unit := do
  IO.FS.writeFile ⟨dir ++ "/" ++ name⟩ "go\n"

private def putReadiness (r : Rec) (p : String) (kind : String)
    (snap : PinnedConnReadiness) : IO Unit := do
  r.put (p ++ "Kind") kind
  r.put (p ++ "Readable") (boolText snap.readable)
  r.put (p ++ "Pending") (natText snap.pendingBytes)
  r.put (p ++ "HalfClosed") (boolText snap.peerHalfClosed)
  r.put (p ++ "Reset") (boolText snap.peerReset)
  r.put (p ++ "Closed") (boolText snap.closed)
  r.put (p ++ "WriteShutdown") (boolText snap.writeShutdown)

private def putReadinessIO (r : Rec) (p : String)
    (res : Except IO.Error PinnedConnReadiness) : IO Unit :=
  match res with
  | .ok snap => putReadiness r p "ok" snap
  | .error e => putReadiness r p s!"error:{errorKind e}" ({} : PinnedConnReadiness)

private def putReadinessNet (r : Rec) (p : String)
    (res : Except LeanIn.Net.Error PinnedConnReadiness) : IO Unit :=
  match res with
  | .ok snap => putReadiness r p "ok" snap
  | .error e => putReadiness r p s!"error:{netKind e}" ({} : PinnedConnReadiness)

private def putBytes (r : Rec) (p : String) (bytes : ByteArray) (errKind : String) : IO Unit := do
  r.put (p ++ "Hex") (hexBytes bytes)
  r.put (p ++ "Len") (natText bytes.size)
  r.put (p ++ "ErrKind") errKind

private def putState (r : Rec) (p : String) (st : Runtime.PinnedConnState) : IO Unit := do
  r.put (p ++ "Closed") (boolText st.closed)
  r.put (p ++ "WriteShutdown") (boolText st.writeShutdown)
  r.put (p ++ "PeerClosed") (boolText st.peerClosed)
  r.put (p ++ "PeerReset") (boolText st.peerReset)

private def aIO {α : Type} (act : IO α) : Task.Async α := Task.Async.ofIO act

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def asAsync {ε α : Type} (a : Task.EAsync ε α) : Task.Async (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def netCapture {α : Type} (a : Task.EAsync LeanIn.Net.Error α) :
    Task.Async (Except LeanIn.Net.Error α) :=
  asAsync a

private def armCapture {α : Type} (a : Task.EAsync OwnerArmRefusal α) :
    Task.EAsync IO.Error (Except OwnerArmRefusal α) :=
  Task.EAsync.ofAsync (asAsync a)

private def joinAwait {α : Type} (cell : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? cell with
    | some v => k v ctx
    | none => Task.Join.onReady cell ctx k⟩

private def resolveJoin {α : Type} (cell : Task.Join α) (v : α) : Task.EAsync IO.Error Unit := do
  let push ← eAsync Task.Async.push
  eIO (Task.Join.resolve cell push v)

private def runWithCtxVal {α : Type} (ctx : Task.Ctx) (a : Task.Async α) : IO (Option α) := do
  let cell ← Std.Mutex.new (none : Option α)
  a.step (fun v _ => cell.atomically do set (some v)) ctx
  cell.atomically do get

private def ownerLanePush {cap : Nat} (e : Runtime.Executor cap) (worker : Nat) :
    Task.Item → BaseIO Unit :=
  fun it => do
    let _ ← Sched.Executor.tryPushPinnedRaw e worker (Task.Item.sendable it).val
    pure ()

private def captureCtx : Task.Async Task.Ctx :=
  ⟨fun k ctx => k ctx ctx⟩

private def connectCapture {cap : Nat} {α : Type} (e : Runtime.Executor cap)
    (addr : Std.Net.SocketAddress)
    (body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α)) :
    Task.EAsync IO.Error (Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)) :=
  ⟨fun k ctx => (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun r ctx' => k (.ok r) ctx') ctx⟩

private def makeWakeQueue (e : Runtime.Executor 256) :
    Task.EAsync IO.Error (Mpsc × WakeRegistration) := do
  let wake ← eIO (SharedWake.new e 0)
  let att ← eIO (SharedWake.attach wake)
  let reg ← match att with
    | .attached reg => pure reg
    | .refused _ => throw (.userError "SharedWake.attach refused")
  let q ← eIO (Mpsc.new 8 8)
  let _ ← eIO (Mpsc.attachOwner q reg.target)
  pure (q, reg)

private def cleanupQueue (q : Mpsc) (reg : WakeRegistration) : Task.EAsync IO.Error Unit := do
  eIO (WakeRegistration.close reg)
  eIO (Mpsc.destroy q)

private def needSlot {α : Type} (r : Except OwnerArmRefusal (Submitted α)) :
    Task.EAsync IO.Error (Submitted α) := do
  match r with
  | .ok s => pure s
  | .error er => throw (.userError s!"Submitted.start refused: {refusalText er}")

-- --- Pinned-level helper operations ---------------------------------------------------------------

private def observeE (pc : Runtime.PinnedConn) :
    Runtime.Pinned (Except IO.Error PinnedConnReadiness) :=
  Runtime.Pinned.handle
    (do let s ← Runtime.PinnedConn.observeReadiness pc; pure (Except.ok s))
    (fun e => pure (Except.error e))

private def stateE (pc : Runtime.PinnedConn) :
    Runtime.Pinned (Except IO.Error Runtime.PinnedConnState) :=
  Runtime.Pinned.handle
    (do let s ← Runtime.PinnedConn.state pc; pure (Except.ok s))
    (fun e => pure (Except.error e))

private def readinessAsyncE (pc : Runtime.PinnedConn) (size : UInt64 := 64) :
    Runtime.Pinned (Except LeanIn.Net.Error PinnedConnReadiness) :=
  Runtime.Pinned.awaitTask (asAsync (Runtime.PinnedConn.readinessAsync pc size))

private def recvAsyncOnce (pc : Runtime.PinnedConn) (size : UInt64 := 64) :
    Runtime.Pinned (Except LeanIn.Net.Error (Option ByteArray)) :=
  Runtime.Pinned.awaitTask (asAsync (Runtime.PinnedConn.recvAsync pc size))

private partial def recvAsyncLoop (pc : Runtime.PinnedConn) (size : UInt64) (target : Nat)
    (acc : ByteArray) : Runtime.Pinned (ByteArray × String) := do
  let r ← recvAsyncOnce pc size
  match r with
  | .error e => pure (acc, netKind e)
  | .ok none => pure (acc, "none")
  | .ok (some bytes) =>
      let acc' := acc ++ bytes
      if target > 0 && acc'.size >= target then pure (acc', "none")
      else recvAsyncLoop pc size target acc'

private partial def recvPinnedLoop (pc : Runtime.PinnedConn) (size : UInt64) (target : Nat)
    (acc : ByteArray) (stopOption : Bool) : Runtime.Pinned (ByteArray × String) := do
  let res ← Runtime.Pinned.handle
    (do
      if stopOption then
        let d ← Runtime.PinnedConn.recv? pc size
        pure (Except.ok d : Except IO.Error (Option (Option ByteArray)))
      else
        let d ← Runtime.PinnedConn.recv pc size
        let mapped := match d with
          | none => some none
          | some b => some (some b)
        pure (Except.ok mapped : Except IO.Error (Option (Option ByteArray))))
    (fun e => pure (Except.error e))
  match res with
  | .error e => pure (acc, errorKind e)
  | .ok none => pure (acc, "stop")
  | .ok (some none) => pure (acc, "none")
  | .ok (some (some bytes)) =>
      let acc' := acc ++ bytes
      if target > 0 && acc'.size >= target then pure (acc', "none")
      else recvPinnedLoop pc size target acc' stopOption

private partial def recvWithQRest (pc : Runtime.PinnedConn) (hc : Runtime.HarnessClock)
    (controls : Runtime.PinnedRecvControls) (acc : ByteArray) :
    Runtime.Pinned (ByteArray × String) := do
  let r ← Runtime.Pinned.awaitTask
    (asAsync (Runtime.PinnedConn.recvWith? pc (Runtime.HarnessClock.clock hc) controls))
  match r with
  | .error e => pure (acc, netKind e)
  | .ok none => pure (acc, "deadline")
  | .ok (some none) => pure (acc, "none")
  | .ok (some (some bytes)) => recvWithQRest pc hc controls (acc ++ bytes)

private partial def recvWithQLoop (pc : Runtime.PinnedConn) (hc : Runtime.HarnessClock)
    (controls : Runtime.PinnedRecvControls) : Runtime.Pinned (ByteArray × String) := do
  let r ← Runtime.Pinned.awaitTask
    (asAsync (Runtime.PinnedConn.recvWith? pc (Runtime.HarnessClock.clock hc) controls))
  match r with
  | .error e => pure (ByteArray.empty, netKind e)
  | .ok none => pure (ByteArray.empty, "deadline")
  | .ok (some none) => pure (ByteArray.empty, "none")
  | .ok (some (some bytes)) =>
      let (rest, ek) ← recvWithQRest pc hc controls bytes
      pure (rest, ek)

private partial def recvWithPRest (pc : Runtime.PinnedConn) (hc : Runtime.HarnessClock)
    (controls : Runtime.PinnedRecvControls) (acc : ByteArray) :
    Runtime.Pinned (ByteArray × String) := do
  let r ← Runtime.PinnedConn.recvWithPinned pc (Runtime.HarnessClock.clock hc) controls
  match r with
  | .error e => pure (acc, netKind e)
  | .ok none => pure (acc, "deadline")
  | .ok (some none) => pure (acc, "none")
  | .ok (some (some bytes)) => recvWithPRest pc hc controls (acc ++ bytes)

private partial def recvWithPLoop (pc : Runtime.PinnedConn) (hc : Runtime.HarnessClock)
    (controls : Runtime.PinnedRecvControls) : Runtime.Pinned (ByteArray × String) := do
  let r ← Runtime.PinnedConn.recvWithPinned pc (Runtime.HarnessClock.clock hc) controls
  match r with
  | .error e => pure (ByteArray.empty, netKind e)
  | .ok none => pure (ByteArray.empty, "deadline")
  | .ok (some none) => pure (ByteArray.empty, "none")
  | .ok (some (some bytes)) => recvWithPRest pc hc controls bytes

private def readEventOnce (pc : Runtime.PinnedConn) (size : UInt64 := 64) :
    Runtime.Pinned (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
  Runtime.Pinned.awaitTask (asAsync (Runtime.PinnedConn.readEvent pc size))

private partial def readEventLoop (pc : Runtime.PinnedConn) (acc : ByteArray) :
    Runtime.Pinned (ByteArray × String) := do
  let r ← readEventOnce pc 64
  match r with
  | .error e => pure (acc, netKind e)
  | .ok .peerClose => pure (acc, "none")
  | .ok .peerReset => pure (acc, "reset")
  | .ok (.readable bytes) => readEventLoop pc (acc ++ bytes)

private partial def recvDeliverLoop (pc : Runtime.PinnedConn) (acc : ByteArray) :
    Runtime.Pinned (ByteArray × String) := do
  let res ← Runtime.Pinned.handle
    (do let d ← Runtime.PinnedConn.recvOnDeliverRoute pc 64; pure (Except.ok d))
    (fun e => pure (Except.error e))
  match res with
  | .error e => pure (acc, errorKind e)
  | .ok none => pure (acc, "none")
  | .ok (some bytes) => recvDeliverLoop pc (acc ++ bytes)

private partial def recvTimeoutLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (d : Std.Time.Millisecond.Offset) (size : UInt64) (target : Nat) (acc : ByteArray) :
    Runtime.Pinned (ByteArray × String) := do
  let res ← Runtime.Pinned.handle
    (do let r ← Runtime.PinnedConn.recvTimeout pc clock d size; pure (Except.ok r))
    (fun e => pure (Except.error e))
  match res with
  | .error e => pure (acc, errorKind e)
  | .ok none => pure (acc, "deadline")
  | .ok (some none) => pure (acc, "none")
  | .ok (some (some bytes)) =>
      let acc' := acc ++ bytes
      if target > 0 && acc'.size >= target then pure (acc', "none")
      else recvTimeoutLoop pc clock d size target acc'

private partial def recvTimeoutAfterSubmitLoop (pc : Runtime.PinnedConn)
    (schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit)
    (d : Std.Time.Millisecond.Offset) (size : UInt64) (target : Nat) (acc : ByteArray) :
    Runtime.Pinned (ByteArray × String) := do
  let res ← Runtime.Pinned.handle
    (do let r ← Runtime.PinnedConn.recvTimeoutAfterSubmit pc schedule d size; pure (Except.ok r))
    (fun e => pure (Except.error e))
  match res with
  | .error e => pure (acc, errorKind e)
  | .ok none => pure (acc, "deadline")
  | .ok (some none) => pure (acc, "none")
  | .ok (some (some bytes)) =>
      let acc' := acc ++ bytes
      if target > 0 && acc'.size >= target then pure (acc', "none")
      else recvTimeoutAfterSubmitLoop pc schedule d size target acc'

private partial def recvRegisteredLoop (pc : Runtime.PinnedConn) (ackCell : Std.Mutex Nat)
    (acc : ByteArray) (calls : Nat) :
    Runtime.Pinned (ByteArray × String × Nat × String) := do
  let ackAct : IO Unit := ackCell.atomically do modify (fun n => n + 1)
  let res ← Runtime.Pinned.handle
    (do let d ← Runtime.PinnedConn.recvOnRegistered pc 64 ackAct; pure (Except.ok d))
    (fun e => pure (Except.error e))
  let calls' := calls + 1
  match res with
  | .error e => pure (acc, errorKind e, calls', "error")
  | .ok none => pure (acc, "none", calls', "eof")
  | .ok (some bytes) => recvRegisteredLoop pc ackCell (acc ++ bytes) calls'

private partial def partRestLoop (pc : Runtime.PinnedConn) (hc : Runtime.HarnessClock)
    (acc : ByteArray) : Runtime.Pinned (ByteArray × String) := do
  let r ← Runtime.Pinned.awaitTask
    (asAsync (Runtime.PinnedConn.recvWith? pc (Runtime.HarnessClock.clock hc)
      ({ size := 2 } : Runtime.PinnedRecvControls)))
  match r with
  | .error e => pure (acc, netKind e)
  | .ok none => pure (acc, "deadline")
  | .ok (some none) => pure (acc, "none")
  | .ok (some (some bytes)) =>
      if bytes.size == 0 || bytes.size > 2 then pure (acc ++ bytes, "size")
      else partRestLoop pc hc (acc ++ bytes)

private def stepWithSetCancel {ε α : Type} (a : Task.EAsync ε α) :
    Task.Async (Except ε α) :=
  ⟨fun k ctx => do
    let tok ← Task.Cancel.new
    Task.Cancel.set tok
    a.step (fun r ctx' => k r ctx') { ctx with cancel := tok }⟩

private def countCont {ε α : Type} (counter : Std.Mutex Nat) (a : Task.EAsync ε α) :
    Task.Async (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => do
      counter.atomically do modify (fun n => n + 1)
      k r ctx') ctx⟩

private def recvAsyncClass (pc : Runtime.PinnedConn) (size : UInt64 := 64) :
    Runtime.Pinned String := do
  let r ← recvAsyncOnce pc size
  match r with
  | .ok none => pure "eof"
  | .ok (some _) => pure "data"
  | .error e => pure s!"error:{netKind e}"

private def sendAsyncClass (pc : Runtime.PinnedConn) (bytes : ByteArray) :
    Runtime.Pinned String := do
  let r ← Runtime.Pinned.awaitTask (asAsync (Runtime.PinnedConn.sendAsync pc bytes))
  match r with
  | .ok () => pure "ok"
  | .error e => pure s!"error:{netKind e}"

private def resultEventText {ε : Type} (k : ε → String) :
    Except ε Runtime.PinnedConnEvent → String
  | .ok (.readable _) => "ok:readable"
  | .ok .peerClose => "ok:peerClose"
  | .ok .peerReset => "ok:peerReset"
  | .error e => s!"error:{k e}"

private def eventHex : Except LeanIn.Net.Error Runtime.PinnedConnEvent → ByteArray :=
  fun r => match r with
    | .ok (.readable b) => b
    | _ => ByteArray.empty

private def eventLen : Except LeanIn.Net.Error Runtime.PinnedConnEvent → Nat :=
  fun r => match r with
    | .ok (.readable b) => b.size
    | _ => 0

private def eventErrKind : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String :=
  fun r => match r with
    | .ok _ => "none"
    | .error e => netKind e

private def replyErrText : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String
  | .ok _ => "ok"
  | .error e => s!"error:{netKind e}"

-- Payload constants shared with the peer fixture.
private def olr1Payload : ByteArray :=
  ByteArray.mk #[0x4f,0x4c,0x52,0x31,0x2d,0x00,0xff,0x80,0x2d,0x64,0x61,0x74,0x61]
private def olr2Payload : ByteArray := "OLR2-arrive".toUTF8
private def olr3aPayload : ByteArray := "OLR3-half-close-data".toUTF8
private def olr3bPayload : ByteArray := "OLR3-data-only".toUTF8
private def olr3Reply : ByteArray := "OLR3-reply-ok".toUTF8
private def olr4Clean : ByteArray := "OLR4-clean-half-close".toUTF8
private def olr5Follow : ByteArray := "OLR5-after-shutdown".toUTF8
private def olr6Payload (tag : String) : ByteArray := s!"OLR6-{tag}-payload".toUTF8
private def olr7Payload (tag : String) : ByteArray := s!"OLR7-{tag}-data".toUTF8
private def olr8a : ByteArray := "OLR8-a-data".toUTF8
private def olr8b : ByteArray := "OLR8-b-data".toUTF8
private def olr8c : ByteArray := "OLR8-c-data".toUTF8
private def olr9Payload : ByteArray := "OLR9-job-data".toUTF8
private def olr10Late : ByteArray := "OLR10-late-payload".toUTF8
private def olr11Payload : ByteArray := "OLR11-owner-ok".toUTF8
private def olr12Half : ByteArray := "OLR12-half".toUTF8
private def olr12Ev : ByteArray := "OLR12-event".toUTF8

-- =================================================================================================
-- OLR1 — Immediate idle/readable observation and non-consuming readable snapshot
-- =================================================================================================

private def olr1Keys : List String := [
  "exit",
  "idleKind", "idleReadable", "idlePending", "idleHalfClosed", "idleReset", "idleClosed",
  "idleWriteShutdown",
  "arriveKind", "arriveReadable", "arrivePending", "arriveHalfClosed", "arriveReset",
  "arriveClosed", "arriveWriteShutdown",
  "obs1Kind", "obs1Readable", "obs1Pending", "obs1HalfClosed", "obs1Reset", "obs1Closed",
  "obs1WriteShutdown",
  "obs2Kind", "obs2Readable", "obs2Pending", "obs2HalfClosed", "obs2Reset", "obs2Closed",
  "obs2WriteShutdown",
  "recvHex", "recvLen", "recvErrKind",
  "finalKind", "finalReadable", "finalPending", "finalHalfClosed", "finalReset", "finalClosed",
  "finalWriteShutdown"]

private def runOLR1 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr1Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let idle ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "idle" idle)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "send_go")
    let arrive ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "arrive" arrive)
    let obs1 ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "obs1" obs1)
    let obs2 ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "obs2" obs2)
    let (bytes, ek) ← recvAsyncLoop pc 64 olr1Payload.size ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "recv" bytes ek)
    let final ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "final" final)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e (Runtime.loopback port) body
    eIO (r.put "exit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR1" olr1Keys)
  return 0

-- =================================================================================================
-- OLR2 — Awaitable data arrival and already-observed immediate return
-- =================================================================================================

private inductive OLR2Choice where
  | readiness (res : Except LeanIn.Net.Error PinnedConnReadiness)
  | deadline

private def olr2Winner : Except OwnerArmRefusal OLR2Choice → String
  | .ok (.readiness _) => "ok:readiness"
  | .ok .deadline => "deadline"
  | .error e => s!"err:{refusalText e}"

private def olr2Snapshot (res : Except OwnerArmRefusal OLR2Choice) :
    Except LeanIn.Net.Error PinnedConnReadiness :=
  match res with
  | .ok (.readiness rr) => rr
  | _ => .error .deadline

private def olr2Keys : List String := [
  "exit",
  "idleKind", "idleReadable", "idlePending", "idleHalfClosed", "idleReset", "idleClosed",
  "idleWriteShutdown",
  "firstKind", "firstReadable", "firstPending", "firstHalfClosed", "firstReset", "firstClosed",
  "firstWriteShutdown",
  "firstCont", "secondWinner",
  "secondKind", "secondReadable", "secondPending", "secondHalfClosed", "secondReset",
  "secondClosed", "secondWriteShutdown",
  "secondTake",
  "recvHex", "recvLen", "recvErrKind",
  "finalKind", "finalReadable", "finalPending", "finalHalfClosed", "finalReset", "finalClosed",
  "finalWriteShutdown"]

private def runOLR2 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr2Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let idle ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "idle" idle)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "send_go")
    let firstCont ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let first ← Runtime.Pinned.awaitTask (countCont firstCont (Runtime.PinnedConn.readinessAsync pc 64))
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "first" first)
    let contN ← Runtime.PinnedConn.liftIO (α := Nat) (firstCont.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "firstCont" (natText contN))
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let hc ← eIO Runtime.HarnessClock.new
      let clock := Runtime.HarnessClock.clock hc
      let witness ← eIO (Task.Join.new : IO (Task.Join Unit))
      let readOp : Task.Async (Except LeanIn.Net.Error PinnedConnReadiness) := do
        let res ← asAsync (Runtime.PinnedConn.readinessAsync pc' 64)
        let push ← Task.Async.push
        aIO (Task.Join.resolve witness push ())
        pure res
      let sRes ← armCapture (Runtime.Submitted.start readOp)
      let slot ← needSlot sRes
      let _ ← eAsync (joinAwait witness)
      let armRead : Except LeanIn.Net.Error PinnedConnReadiness → OLR2Choice :=
        fun res => OLR2Choice.readiness res
      let sel ← eAsync (asAsync (Runtime.selectOwner
        (Runtime.SelectArm.submitted slot armRead)
        [Runtime.SelectArm.deadline clock 0 OLR2Choice.deadline]))
      let take ← eIO (Runtime.Submitted.take? slot)
      eIO do
        r.put "secondWinner" (olr2Winner sel)
        putReadinessNet r "second" (olr2Snapshot sel)
        r.put "secondTake" (optText (fun _ => "some") take))
    let (bytes, ek) ← recvAsyncLoop pc 64 olr2Payload.size ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "recv" bytes ek)
    let final ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "final" final)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e (Runtime.loopback port) body
    eIO (r.put "exit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR2" olr2Keys)
  return 0

-- =================================================================================================
-- OLR3 — Peer half-close after data, local write still works, repeated EOF, data-only control
-- =================================================================================================

private def olr3Keys : List String := [
  "exit",
  "firstKind", "firstReadable", "firstPending", "firstHalfClosed", "firstReset", "firstClosed",
  "firstWriteShutdown",
  "recvHex", "recvLen", "recvErrKind",
  "halfKind", "halfReadable", "halfPending", "halfHalfClosed", "halfReset", "halfClosed",
  "halfWriteShutdown",
  "half2Kind", "half2Readable", "half2Pending", "half2HalfClosed", "half2Reset", "half2Closed",
  "half2WriteShutdown",
  "eof1", "eof2", "sendKind",
  "cFirstKind", "cFirstReadable", "cFirstPending", "cFirstHalfClosed", "cFirstReset",
  "cFirstClosed", "cFirstWriteShutdown",
  "cRecvHex", "cRecvLen", "cRecvErrKind",
  "cPostKind", "cPostReadable", "cPostPending", "cPostHalfClosed", "cPostReset", "cPostClosed",
  "cPostWriteShutdown"]

private def runOLR3 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr3Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let body1 : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let first ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "first" first)
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "recv" bytes ek)
    let half ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "half" half)
    let half2 ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "half2" half2)
    let eof1 ← recvAsyncClass pc 64
    let eof2 ← recvAsyncClass pc 64
    let sendKind ← sendAsyncClass pc olr3Reply
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "eof1" eof1
      r.put "eof2" eof2
      r.put "sendKind" sendKind
    pure (.ok ())
  let body2 : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let cFirst ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "cFirst" cFirst)
    let (bytes, ek) ← recvAsyncLoop pc 64 olr3bPayload.size ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "cRecv" bytes ek)
    let cPost ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "cPost" cPost)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res1 ← connectCapture e addr body1
    eIO (r.put "exit" (connExit res1))
    let _ ← connectCapture e addr body2
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR3" olr3Keys)
  return 0

-- =================================================================================================
-- OLR4 — Reset/full-close-class peer via SO_LINGER(1,0) vs clean half-close control
-- =================================================================================================

private def olr4Keys : List String := [
  "exit",
  "rIdleKind", "rIdleReadable", "rIdlePending", "rIdleHalfClosed", "rIdleReset", "rIdleClosed",
  "rIdleWriteShutdown",
  "rAwaitKind", "rAwaitReadable", "rAwaitPending", "rAwaitHalfClosed", "rAwaitReset",
  "rAwaitClosed", "rAwaitWriteShutdown",
  "rAfterKind", "rAfterReadable", "rAfterPending", "rAfterHalfClosed", "rAfterReset",
  "rAfterClosed", "rAfterWriteShutdown",
  "cAwaitKind", "cAwaitReadable", "cAwaitPending", "cAwaitHalfClosed", "cAwaitReset",
  "cAwaitClosed", "cAwaitWriteShutdown",
  "cRecvHex", "cRecvLen", "cRecvErrKind",
  "cAfterKind", "cAfterReadable", "cAfterPending", "cAfterHalfClosed", "cAfterReset",
  "cAfterClosed", "cAfterWriteShutdown"]

private def runOLR4 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr4Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let resetBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let rIdle ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "rIdle" rIdle)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "reset_arm")
    let rAwait ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "rAwait" rAwait)
    let rAfter ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "rAfter" rAfter)
    pure (.ok ())
  let cleanBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let cAwait ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "cAwait" cAwait)
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "cRecv" bytes ek)
    let cAfter ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "cAfter" cAfter)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e addr resetBody
    eIO (r.put "exit" (connExit res))
    let _ ← connectCapture e addr cleanBody
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR4" olr4Keys)
  return 0

-- =================================================================================================
-- OLR5 — Local write-shutdown vs explicit close vs owner-stop mapping
-- =================================================================================================

private inductive OLR5Choice where
  | readiness (res : Except LeanIn.Net.Error PinnedConnReadiness)
  | timer

private def olr5Winner : Except OwnerArmRefusal OLR5Choice → String
  | .ok (.readiness _) => "ok:readiness"
  | .ok .timer => "timer"
  | .error e => s!"err:{refusalText e}"

private def olr5Snapshot (res : Except OwnerArmRefusal OLR5Choice) :
    Except LeanIn.Net.Error PinnedConnReadiness :=
  match res with
  | .ok (.readiness rr) => rr
  | _ => .error .deadline

private def olr5Keys : List String := [
  "exit",
  "aPreKind", "aPreReadable", "aPrePending", "aPreHalfClosed", "aPreReset", "aPreClosed",
  "aPreWriteShutdown",
  "aShut1", "aShut2",
  "aPost1Kind", "aPost1Readable", "aPost1Pending", "aPost1HalfClosed", "aPost1Reset",
  "aPost1Closed", "aPost1WriteShutdown",
  "aPost2Kind", "aPost2Readable", "aPost2Pending", "aPost2HalfClosed", "aPost2Reset",
  "aPost2Closed", "aPost2WriteShutdown",
  "aAwaitKind", "aAwaitReadable", "aAwaitPending", "aAwaitHalfClosed", "aAwaitReset",
  "aAwaitClosed", "aAwaitWriteShutdown",
  "aRecvHex", "aRecvLen", "aRecvErrKind", "aEof",
  "aFinalKind", "aFinalReadable", "aFinalPending", "aFinalHalfClosed", "aFinalReset",
  "aFinalClosed", "aFinalWriteShutdown",
  "bPreKind", "bPreReadable", "bPrePending", "bPreHalfClosed", "bPreReset", "bPreClosed",
  "bPreWriteShutdown",
  "bClose",
  "bObsKind", "bObsReadable", "bObsPending", "bObsHalfClosed", "bObsReset", "bObsClosed",
  "bObsWriteShutdown",
  "bAsyncKind", "bAsyncReadable", "bAsyncPending", "bAsyncHalfClosed", "bAsyncReset",
  "bAsyncClosed", "bAsyncWriteShutdown",
  "bShut",
  "cWinner", "cCont", "cWc", "cPend", "cTake",
  "cSnapKind", "cSnapReadable", "cSnapPending", "cSnapHalfClosed", "cSnapReset", "cSnapClosed",
  "cSnapWriteShutdown",
  "cObsKind", "cObsReadable", "cObsPending", "cObsHalfClosed", "cObsReset", "cObsClosed",
  "cObsWriteShutdown",
  "dResultKind", "dResultReadable", "dResultPending", "dResultHalfClosed", "dResultReset",
  "dResultClosed", "dResultWriteShutdown",
  "dCont"]

private def pinnedShutdownE (pc : Runtime.PinnedConn) :
    Runtime.Pinned (Except IO.Error Unit) :=
  Runtime.Pinned.handle
    (do let _ ← Runtime.PinnedConn.shutdown pc; pure (Except.ok ()))
    (fun e => pure (Except.error e))

private def pinnedCloseE (pc : Runtime.PinnedConn) :
    Runtime.Pinned (Except IO.Error Unit) :=
  Runtime.Pinned.handle
    (do let _ ← Runtime.PinnedConn.close pc; pure (Except.ok ()))
    (fun e => pure (Except.error e))

private def unitExceptText (kind : IO.Error → String) : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error e => s!"error:{kind e}"

private def writeDResult (r : Rec) (txt : String) : IO Unit := do
  let closed := txt == "ok:yes"
  let kind := if txt.startsWith "ok:" then "ok" else txt
  putReadiness r "dResult" kind
    { readable := false, pendingBytes := 0, peerHalfClosed := false, peerReset := false,
      closed := closed, writeShutdown := false }

private def runOLR5 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr5Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let bodyA : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let aPre ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "aPre" aPre)
    let shut1 ← pinnedShutdownE pc
    let shut2 ← pinnedShutdownE pc
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "aShut1" (unitExceptText errorKind shut1)
      r.put "aShut2" (unitExceptText errorKind shut2)
    let aPost1 ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "aPost1" aPost1)
    let aPost2 ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "aPost2" aPost2)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "a_go")
    let aAwait ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aAwait" aAwait)
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    let aEof := if ek == "none" then "eof" else s!"error:{ek}"
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "aRecv" bytes ek)
    let aFinal ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "aEof" aEof
      putReadinessIO r "aFinal" aFinal
    pure (.ok ())
  let bodyB : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let bPre ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "bPre" bPre)
    let bClose ← pinnedCloseE pc
    let bObs ← observeE pc
    let bAsyncRoute ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx =>
        (Runtime.PinnedConn.readinessAsync pc' 64).step
          (fun res cctx => k (.ok res) cctx) ctx⟩ :
        Task.EAsync IO.Error (Except LeanIn.Net.Error PinnedConnReadiness)))
    let bAsync : Except LeanIn.Net.Error PinnedConnReadiness :=
      match bAsyncRoute with
      | .ok res => res
      | .error e => .error (.io (toString e))
    let bShut ← pinnedShutdownE pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      r.put "bClose" (unitExceptText errorKind bClose)
      putReadinessIO r "bObs" bObs
      putReadinessNet r "bAsync" bAsync
      r.put "bShut" (unitExceptText errorKind bShut)
      resume (.value ()))
    pure (.ok ())
  let bodyC : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let closeGo ← Runtime.PinnedConn.liftIO (α := Gate) Gate.new
    let armedJoin ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let base := Runtime.HarnessClock.clock hc
    let clock : Runtime.Clock :=
      { base with
        scheduleCancel := fun d cancel fire onCancel => do
          let retire ← base.scheduleCancel d cancel fire onCancel
          let _ ← Task.Join.resolveFirst? armedJoin (ownerLanePush e 0) ()
          pure retire }
    let _ ← Runtime.Pinned.spawn (do
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        let _ ← IO.asTask (do
            Gate.wait closeGo
            resume (.value ())) _root_.Task.Priority.dedicated
        pure ())
      Runtime.PinnedConn.close pc
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let readOp : Task.Async (Except LeanIn.Net.Error PinnedConnReadiness) :=
        asAsync (Runtime.PinnedConn.readinessAsync pc' 64)
      let slot ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      let armRead : Except LeanIn.Net.Error PinnedConnReadiness → OLR5Choice :=
        fun res => OLR5Choice.readiness res
      let contCell ← eIO (Std.Mutex.new (0 : Nat))
      let child ← eAsync (Task.Async.spawn
        (show Task.Async (Except OwnerArmRefusal OLR5Choice) from do
          let res ← asAsync (Runtime.selectOwner
            (Runtime.SelectArm.submitted slot armRead)
            [Runtime.SelectArm.timer clock (100000 : Std.Time.Millisecond.Offset) OLR5Choice.timer])
          let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
          pure res))
      let _ ← eAsync (joinAwait armedJoin)
      eIO (Gate.signal closeGo)
      let selRes ← eAsync (Task.Async.await child)
      let contN ← eIO (show IO Nat from contCell.atomically do get)
      let wc ← eIO (Runtime.Submitted.waiterCount slot)
      let pend ← eIO (Runtime.HarnessClock.pending hc)
      let take ← eIO (Runtime.Submitted.take? slot)
      eIO do
        r.put "cWinner" (olr5Winner selRes)
        r.put "cCont" (natText contN)
        r.put "cWc" (natText wc)
        r.put "cPend" (natText pend)
        r.put "cTake" (optText (fun _ => "some") take)
        putReadinessNet r "cSnap" (olr5Snapshot selRes))
    let cObs ← observeE pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      putReadinessIO r "cObs" cObs
      resume (.value ()))
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let resA ← connectCapture e addr bodyA
    let _ ← connectCapture e addr bodyB
    let _ ← connectCapture e addr bodyC
    eIO (r.put "exit" (connExit resA))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  let eD : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let carriersD ← Runtime.startCarriers eD 1
  let armedGate ← Gate.new
  let dDone ← Gate.new
  let dContCell ← Std.Mutex.new (0 : Nat)
  let dResultCell ← Std.Mutex.new ("none" : String)
  let bodyD : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
        (Runtime.PinnedConn.readinessAsync pc' 64).step (fun res cctx => do
          let txt := match res with
            | .ok s => s!"ok:{boolText s.closed}"
            | .error e => s!"error:{netKind e}"
          dResultCell.atomically do set txt
          dContCell.atomically do modify (fun n => n + 1)
          Gate.signal dDone
          k (.ok () : Except IO.Error Unit) cctx) ctx
        Gate.signal armedGate⟩ : Task.EAsync IO.Error Unit))
    pure (.ok ())
  let helper : Task.EAsync IO.Error Unit := do
    try
      let _ ← connectCapture eD addr bodyD
      pure ()
    catch _ => pure ()
  let _ ← Runtime.Spawn.spawnCallerLane eD helper
  armedGate.wait
  let stopTask ← IO.asTask (do Sched.Executor.stop eD; pure ()) _root_.Task.Priority.dedicated
  let _ ← IO.wait stopTask
  dDone.wait
  let dResult ← dResultCell.atomically do pure (← get)
  let dCont ← dContCell.atomically do pure (← get)
  writeDResult r dResult
  r.put "dCont" (natText dCont)
  try
    Runtime.Carriers.stop carriersD
    Runtime.Carriers.join carriersD
  catch _ => pure ()
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR5" olr5Keys)
  return 0

-- =================================================================================================
-- OLR6 — Non-consuming stream preservation across direct receive surfaces and first-wins
-- =================================================================================================

private def olr6Keys : List String := [
  "exit",
  "aRecvKind", "aRecvReadable", "aRecvPending", "aRecvHalfClosed", "aRecvReset", "aRecvClosed",
  "aRecvWriteShutdown",
  "recvHex", "recvLen", "recvErrKind",
  "aRecvqKind", "aRecvqReadable", "aRecvqPending", "aRecvqHalfClosed", "aRecvqReset",
  "aRecvqClosed", "aRecvqWriteShutdown",
  "recvqHex", "recvqLen", "recvqErrKind",
  "aWithqKind", "aWithqReadable", "aWithqPending", "aWithqHalfClosed", "aWithqReset",
  "aWithqClosed", "aWithqWriteShutdown",
  "withqHex", "withqLen", "withqErrKind",
  "aWithpKind", "aWithpReadable", "aWithpPending", "aWithpHalfClosed", "aWithpReset",
  "aWithpClosed", "aWithpWriteShutdown",
  "withpHex", "withpLen", "withpErrKind",
  "aAsyncKind", "aAsyncReadable", "aAsyncPending", "aAsyncHalfClosed", "aAsyncReset",
  "aAsyncClosed", "aAsyncWriteShutdown",
  "asyncHex", "asyncLen", "asyncErrKind",
  "aEvKind", "aEvReadable", "aEvPending", "aEvHalfClosed", "aEvReset", "aEvClosed",
  "aEvWriteShutdown",
  "evHex", "evLen", "evErrKind",
  "aPartKind", "aPartReadable", "aPartPending", "aPartHalfClosed", "aPartReset", "aPartClosed",
  "aPartWriteShutdown",
  "partFirstLen",
  "partAfterFirstKind", "partAfterFirstReadable", "partAfterFirstPending",
  "partAfterFirstHalfClosed", "partAfterFirstReset", "partAfterFirstClosed",
  "partAfterFirstWriteShutdown",
  "partHex", "partLen", "partErrKind",
  "aStopKind", "aStopReadable", "aStopPending", "aStopHalfClosed", "aStopReset", "aStopClosed",
  "aStopWriteShutdown",
  "stopKind",
  "stopAfterHex", "stopAfterLen", "stopAfterErrKind",
  "aCancelKind", "aCancelReadable", "aCancelPending", "aCancelHalfClosed", "aCancelReset",
  "aCancelClosed", "aCancelWriteShutdown",
  "cancelKind",
  "cancelAfterHex", "cancelAfterLen", "cancelAfterErrKind",
  "aCloseKind", "aCloseReadable", "aClosePending", "aCloseHalfClosed", "aCloseReset",
  "aCloseClosed", "aCloseWriteShutdown",
  "closeObsKind", "closeObsReadable", "closeObsPending", "closeObsHalfClosed", "closeObsReset",
  "closeObsClosed", "closeObsWriteShutdown",
  "closeRecvOutcome"]

private def runOLR6 (port : UInt16) (_workDir : String) : IO UInt32 := do
  let r ← Rec.new olr6Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let bodyRecv : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aRecv" a)
    let (bytes, ek) ← recvPinnedLoop pc 64 0 ByteArray.empty false
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "recv" bytes ek)
    pure (.ok ())
  let bodyRecvq : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aRecvq" a)
    let (bytes, ek) ← recvPinnedLoop pc 64 0 ByteArray.empty true
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "recvq" bytes ek)
    pure (.ok ())
  let bodyWithq : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aWithq" a)
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let (bytes, ek) ← recvWithQLoop pc hc ({} : Runtime.PinnedRecvControls)
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "withq" bytes ek)
    pure (.ok ())
  let bodyWithp : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aWithp" a)
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let (bytes, ek) ← recvWithPLoop pc hc ({} : Runtime.PinnedRecvControls)
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "withp" bytes ek)
    pure (.ok ())
  let bodyAsync : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aAsync" a)
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "async" bytes ek)
    pure (.ok ())
  let bodyEv : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aEv" a)
    let (bytes, ek) ← readEventLoop pc ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "ev" bytes ek)
    pure (.ok ())
  let bodyPart : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aPart" a)
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let r1 ← Runtime.Pinned.awaitTask
      (asAsync (Runtime.PinnedConn.recvWith? pc (Runtime.HarnessClock.clock hc)
        ({ size := 2 } : Runtime.PinnedRecvControls)))
    match r1 with
    | .error e => do
        Runtime.PinnedConn.liftIO (α := Unit) do
          r.put "partFirstLen" "0"
          putReadiness r "partAfterFirst" s!"error:{netKind e}" ({ } : PinnedConnReadiness)
          putBytes r "part" ByteArray.empty (netKind e)
    | .ok none => do
        Runtime.PinnedConn.liftIO (α := Unit) do
          r.put "partFirstLen" "0"
          putBytes r "part" ByteArray.empty "deadline"
    | .ok (some none) => do
        Runtime.PinnedConn.liftIO (α := Unit) do
          r.put "partFirstLen" "0"
          putBytes r "part" ByteArray.empty "none"
    | .ok (some (some bytes)) => do
        Runtime.PinnedConn.liftIO (α := Unit) (r.put "partFirstLen" (natText bytes.size))
        let snap ← observeE pc
        Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "partAfterFirst" snap)
        if bytes.size == 0 || bytes.size > 2 then
          Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "part" bytes "size")
        else
          let (allBytes, ek) ← partRestLoop pc hc bytes
          Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "part" allBytes ek)
    pure (.ok ())
  let bodyStop : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aStop" a)
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let stopJoin ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
    let stopTok ← Runtime.PinnedConn.liftIO (α := Task.Cancel) Task.Cancel.new
    Runtime.PinnedConn.liftIO (α := Unit) (do Task.Cancel.set stopTok; pure ())
    let stopHandle : Task.Task Unit := ⟨stopJoin, stopTok⟩
    let res ← Runtime.PinnedConn.recvWithPinned pc (Runtime.HarnessClock.clock hc)
      ({ stop := some stopHandle } : Runtime.PinnedRecvControls)
    let stopKind := match res with
      | .ok _ => "ok"
      | .error e => s!"error:{netKind e}"
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "stopKind" stopKind)
    let (bytes, ek) ← recvWithPLoop pc hc ({} : Runtime.PinnedRecvControls)
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "stopAfter" bytes ek)
    pure (.ok ())
  let bodyCancel : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aCancel" a)
    let res ← Runtime.Pinned.awaitTask
      (stepWithSetCancel (Runtime.PinnedConn.recvAsync pc 64))
    let cancelKind := match res with
      | .ok _ => "ok"
      | .error e => s!"error:{netKind e}"
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "cancelKind" cancelKind)
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "cancelAfter" bytes ek)
    pure (.ok ())
  let bodyClose : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aClose" a)
    let _ ← pinnedCloseE pc
    let closeObs ← observeE pc
    let outcome ← Runtime.Pinned.handle
      (do
        let d ← Runtime.PinnedConn.recv pc 64
        pure (match d with
          | some _ => "data"
          | none => "none"))
      (fun _ => pure "error")
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      putReadinessIO r "closeObs" closeObs
      r.put "closeRecvOutcome" outcome
      resume (.value ()))
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res0 ← connectCapture e addr bodyRecv
    let _ ← connectCapture e addr bodyRecvq
    let _ ← connectCapture e addr bodyWithq
    let _ ← connectCapture e addr bodyWithp
    let _ ← connectCapture e addr bodyAsync
    let _ ← connectCapture e addr bodyEv
    let _ ← connectCapture e addr bodyPart
    let _ ← connectCapture e addr bodyStop
    let _ ← connectCapture e addr bodyCancel
    let _ ← connectCapture e addr bodyClose
    eIO (r.put "exit" (connExit res0))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR6" olr6Keys)
  return 0

-- =================================================================================================
-- OLR7 — Remaining receive surfaces, deadline-vs-lookahead ordering, compiled lowering
-- =================================================================================================

private def olr7Keys : List String := [
  "exit",
  "aDeliverKind", "aDeliverReadable", "aDeliverPending", "aDeliverHalfClosed", "aDeliverReset",
  "aDeliverClosed", "aDeliverWriteShutdown",
  "deliverHex", "deliverLen", "deliverErrKind",
  "aTimeoutKind", "aTimeoutReadable", "aTimeoutPending", "aTimeoutHalfClosed", "aTimeoutReset",
  "aTimeoutClosed", "aTimeoutWriteShutdown",
  "timeoutScheduleCount",
  "timeoutHex", "timeoutLen", "timeoutErrKind",
  "timeoutCtrlSchedule", "timeoutCtrlClass",
  "aTimeoutSubmitKind", "aTimeoutSubmitReadable", "aTimeoutSubmitPending",
  "aTimeoutSubmitHalfClosed", "aTimeoutSubmitReset", "aTimeoutSubmitClosed",
  "aTimeoutSubmitWriteShutdown",
  "timeoutSubmitSchedule",
  "timeoutSubmitHex", "timeoutSubmitLen", "timeoutSubmitErrKind",
  "timeoutSubmitCtrlSchedule", "timeoutSubmitCtrlClass",
  "aRegisteredKind", "aRegisteredReadable", "aRegisteredPending", "aRegisteredHalfClosed",
  "aRegisteredReset", "aRegisteredClosed", "aRegisteredWriteShutdown",
  "regCalls", "regAckCount", "regEof",
  "registeredHex", "registeredLen", "registeredErrKind",
  "lrWithSnapKind", "lrWithSnapReadable", "lrWithSnapPending", "lrWithSnapHalfClosed",
  "lrWithSnapReset", "lrWithSnapClosed", "lrWithSnapWriteShutdown",
  "lrWithHex", "lrWithLen", "lrWithErrKind",
  "lrAsyncSnapKind", "lrAsyncSnapReadable", "lrAsyncSnapPending", "lrAsyncSnapHalfClosed",
  "lrAsyncSnapReset", "lrAsyncSnapClosed", "lrAsyncSnapWriteShutdown",
  "lrAsyncHex", "lrAsyncLen", "lrAsyncErrKind",
  "lrOwnerTid", "lrResumeTid"]

private def recvTimeoutCtrlClass (res : Except IO.Error (Option (Option ByteArray))) : String :=
  match res with
  | .error e => s!"error:{errorKind e}"
  | .ok none => "none"
  | .ok (some none) => "eof"
  | .ok (some (some _)) => "data"

private def collectWithTwo
    (r1 r2 : Except LeanIn.Net.Error (Option (Option ByteArray))) : ByteArray × String :=
  match r1, r2 with
  | .error e, _ => (ByteArray.empty, netKind e)
  | _, .error e => (ByteArray.empty, netKind e)
  | .ok (some (some b1)), .ok (some none) => (b1, "none")
  | .ok (some (some b1)), .ok (some (some b2)) => (b1 ++ b2, "none")
  | .ok none, _ => (ByteArray.empty, "deadline")
  | .ok (some none), .ok none => (ByteArray.empty, "deadline")
  | _, .ok none => (ByteArray.empty, "deadline")
  | .ok (some none), _ => (ByteArray.empty, "none")

private def collectAsyncTwo
    (r1 r2 : Except LeanIn.Net.Error (Option ByteArray)) : ByteArray × String :=
  match r1, r2 with
  | .error e, _ => (ByteArray.empty, netKind e)
  | _, .error e => (ByteArray.empty, netKind e)
  | .ok (some b1), .ok none => (b1, "none")
  | .ok (some b1), .ok (some b2) => (b1 ++ b2, "none")
  | .ok none, .ok none => (ByteArray.empty, "none")
  | .ok none, _ => (ByteArray.empty, "none")

private async def lrMachineWith (c : Runtime.PinnedConn)
    (push : Task.Item → BaseIO Unit) (hc : Runtime.HarnessClock) (r : Rec) : String := do
  let s : Except LeanIn.Net.Error PinnedConnReadiness :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.readinessAsync c 64))
  (do putReadinessNet r "lrWithSnap" s)
  let r1 : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c (Runtime.HarnessClock.clock hc)
        ({} : Runtime.PinnedRecvControls)))
  let r2 : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c (Runtime.HarnessClock.clock hc)
        ({} : Runtime.PinnedRecvControls)))
  (do
    let tid ← tidNow
    r.put "lrResumeTid" (natText tid)
    let (bytes, ek) := collectWithTwo r1 r2
    putBytes r "lrWith" bytes ek)
  return "lrWith-done"

private async def lrMachineAsync (c : Runtime.PinnedConn)
    (push : Task.Item → BaseIO Unit) (_hc : Runtime.HarnessClock) (r : Rec) : String := do
  let s : Except LeanIn.Net.Error PinnedConnReadiness :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.readinessAsync c 64))
  (do putReadinessNet r "lrAsyncSnap" s)
  let r1 : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 64))
  let r2 : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 64))
  (do
    let tid ← tidNow
    r.put "lrResumeTid" (natText tid)
    let (bytes, ek) := collectAsyncTwo r1 r2
    putBytes r "lrAsync" bytes ek)
  return "lrAsync-done"

private def runOLR7 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr7Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let bodyDeliver : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aDeliver" a)
    let (bytes, ek) ← recvDeliverLoop pc ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "deliver" bytes ek)
    pure (.ok ())
  let bodyTimeout : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aTimeout" a)
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let base := Runtime.HarnessClock.clock hc
    let count ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let clock : Runtime.Clock :=
      { base with
        schedule := fun d cancel fire => do
          count.atomically do modify (fun n => n + 1)
          base.schedule d cancel fire }
    let (bytes, ek) ← recvTimeoutLoop pc clock 100000 64
      (olr7Payload "timeout").size ByteArray.empty
    let n ← Runtime.PinnedConn.liftIO (α := Nat) (count.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "timeoutScheduleCount" (natText n)
      putBytes r "timeout" bytes ek
    pure (.ok ())
  let bodyTimeoutCtrl : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let hc ← Runtime.PinnedConn.liftIO (α := Runtime.HarnessClock) Runtime.HarnessClock.new
    let base := Runtime.HarnessClock.clock hc
    let count ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let clock : Runtime.Clock :=
      { base with
        schedule := fun _ cancel fire => do
          count.atomically do modify (fun n => n + 1)
          if !(← Task.Cancel.isSet cancel) then fire }
    let res ← Runtime.Pinned.handle
      (do let x ← Runtime.PinnedConn.recvTimeout pc clock 100000 64; pure (Except.ok x))
      (fun e => pure (Except.error e))
    let n ← Runtime.PinnedConn.liftIO (α := Nat) (count.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "timeoutCtrlSchedule" (natText n)
      r.put "timeoutCtrlClass" (recvTimeoutCtrlClass res)
    pure (.ok ())
  let bodyTimeoutSubmit : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aTimeoutSubmit" a)
    let count ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit :=
      fun _ cancel fire => do
        count.atomically do modify (fun n => n + 1)
        if !(← Task.Cancel.isSet cancel) then fire
    let (bytes, ek) ← recvTimeoutAfterSubmitLoop pc schedule 100000 64
      (olr7Payload "timeoutSubmit").size ByteArray.empty
    let n ← Runtime.PinnedConn.liftIO (α := Nat) (count.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "timeoutSubmitSchedule" (natText n)
      putBytes r "timeoutSubmit" bytes ek
    pure (.ok ())
  let bodyTimeoutSubmitCtrl : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let count ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit :=
      fun _ cancel fire => do
        count.atomically do modify (fun n => n + 1)
        if !(← Task.Cancel.isSet cancel) then fire
    let res ← Runtime.Pinned.handle
      (do let x ← Runtime.PinnedConn.recvTimeoutAfterSubmit pc schedule 100000 64; pure (Except.ok x))
      (fun e => pure (Except.error e))
    let n ← Runtime.PinnedConn.liftIO (α := Nat) (count.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "timeoutSubmitCtrlSchedule" (natText n)
      r.put "timeoutSubmitCtrlClass" (recvTimeoutCtrlClass res)
    pure (.ok ())
  let bodyRegistered : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let a ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "aRegistered" a)
    let ackCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let (bytes, ek, calls, eofText) ← recvRegisteredLoop pc ackCell ByteArray.empty 0
    let acks ← Runtime.PinnedConn.liftIO (α := Nat) (ackCell.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "regCalls" (natText calls)
      r.put "regAckCount" (natText acks)
      r.put "regEof" eofText
      putBytes r "registered" bytes ek
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res0 ← connectCapture e addr bodyDeliver
    let _ ← connectCapture e addr bodyTimeout
    let _ ← connectCapture e addr bodyTimeoutCtrl
    let _ ← connectCapture e addr bodyTimeoutSubmit
    let _ ← connectCapture e addr bodyTimeoutSubmitCtrl
    let _ ← connectCapture e addr bodyRegistered
    eIO (r.put "exit" (connExit res0))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  let runLowering (tag : String) (useWith : Bool) : IO Unit := do
    let eL : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
    let hooks ← Runtime.Hooks.new
    let hc ← Runtime.HarnessClock.new
    let portPath := s!"{workDir}/{tag}_port"
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit :=
      fun a _ => IO.FS.writeFile ⟨portPath⟩ (toString a ++ "\n")
    let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let ownerTid ← Runtime.PinnedConn.liftIO (α := Nat) (do return (← IO.getTID).toNat)
      Runtime.PinnedConn.liftIO (α := Unit) (r.put "lrOwnerTid" (natText ownerTid))
      let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
        if useWith then lrMachineWith pc' (Runtime.sharedPush eL) hc r
        else lrMachineAsync pc' (Runtime.sharedPush eL) hc r)
      pure ()
    let (_, outcome) ← Runtime.serveGroupCarriers eL hooks 2 (Runtime.loopback 0)
      (some 1) true announce handler
    match outcome with
    | .ok () => pure ()
    | .error e => throw (IO.userError s!"OLR7 lowering {tag}: {errorText e}")
  runLowering "lrWith" true
  runLowering "lrAsync" false
  say (← r.line "record:ownerlanereadiness|case=OLR7" olr7Keys)
  return 0

-- =================================================================================================
-- OLR8 — Submitted/selectOwner composition, losing-arm retention, re-arm, foreign slot
-- =================================================================================================

private inductive OLR8Choice where
  | readiness (res : Except LeanIn.Net.Error PinnedConnReadiness)
  | mail (r : OwnerReady)
  | timer

private def olr8Winner : Except OwnerArmRefusal OLR8Choice → String
  | .ok (.readiness _) => "ok:readiness"
  | .ok (.mail r) => s!"ok:mail:{readyText r}"
  | .ok .timer => "timer"
  | .error e => s!"err:{refusalText e}"

private def olr8Snapshot (res : Except OwnerArmRefusal OLR8Choice) :
    Except LeanIn.Net.Error PinnedConnReadiness :=
  match res with
  | .ok (.readiness rr) => rr
  | _ => .error .deadline

private def olr8Keys : List String := [
  "exit",
  "aPreWcSock", "aPreWcMail", "aPrePend", "aPreArmed",
  "aWinner",
  "aSnapKind", "aSnapReadable", "aSnapPending", "aSnapHalfClosed", "aSnapReset", "aSnapClosed",
  "aSnapWriteShutdown",
  "aCont", "aWcSock", "aWcMail", "aPend",
  "aRecvHex", "aRecvLen", "aRecvErrKind",
  "bPreWcSock", "bPreWcMail", "bPrePend", "bPreArmed",
  "bAdvanced",
  "bWinner",
  "bCont", "bPendPost", "bWcSockPost", "bWcMailPost",
  "bRearmWinner",
  "bRearmSnapKind", "bRearmSnapReadable", "bRearmSnapPending", "bRearmSnapHalfClosed",
  "bRearmSnapReset", "bRearmSnapClosed", "bRearmSnapWriteShutdown",
  "bRearmWc", "bRearmTake",
  "bOfferC", "bOfferD",
  "bRearmMail", "bRearmMailTake",
  "bDrainC", "bDrainD", "bDrainCtl", "bDrainData",
  "bRecvHex", "bRecvLen", "bRecvErrKind",
  "foreignRefusal",
  "ownerRearmWinner",
  "ownerRearmSnapKind", "ownerRearmSnapReadable", "ownerRearmSnapPending",
  "ownerRearmSnapHalfClosed", "ownerRearmSnapReset", "ownerRearmSnapClosed",
  "ownerRearmSnapWriteShutdown",
  "ownerRearmTake"]

private def cleanQSafe (q : Mpsc) (reg : WakeRegistration) : IO Unit := do
  try
    WakeRegistration.close reg
    Mpsc.destroy q
  catch _ => pure ()

private def runOLR8 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr8Keys
  let e0 : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let e1 : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let c0 ← Runtime.startCarriers e0 2
  let c1 ← Runtime.startCarriers e1 1
  let done ← Gate.new
  let addr := Runtime.loopback port
  let hc ← Runtime.HarnessClock.new
  let slotCell ← Std.Mutex.new (none : Option (Submitted (Except LeanIn.Net.Error PinnedConnReadiness)))
  let cSlotReady ← Gate.new
  let foreignDone ← Task.Join.new
  let bodyA : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let armedJoin ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
    let base := Runtime.HarnessClock.clock hc
    let clock : Runtime.Clock :=
      { base with
        scheduleCancel := fun d cancel fire onCancel => do
          let retire ← base.scheduleCancel d cancel fire onCancel
          let _ ← Task.Join.resolveFirst? armedJoin (ownerLanePush e0 0) ()
          pure retire }
    let qr ← Runtime.Pinned.awaitTask (asAsync (makeWakeQueue e0))
    let (q, reg) ← match qr with
      | .ok v => pure v
      | .error e => throw e
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let readOp : Task.Async (Except LeanIn.Net.Error PinnedConnReadiness) :=
        asAsync (Runtime.PinnedConn.readinessAsync pc' 64)
      let sSock ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      let sMail ← needSlot (← armCapture (Runtime.Submitted.start (Mpsc.awaitOwner q)))
      let armSock : Except LeanIn.Net.Error PinnedConnReadiness → OLR8Choice :=
        fun res => OLR8Choice.readiness res
      let armMail : OwnerReady → OLR8Choice := fun rr => OLR8Choice.mail rr
      let contCell ← eIO (Std.Mutex.new (0 : Nat))
      let child ← eAsync (Task.Async.spawn
        (show Task.Async (Except OwnerArmRefusal OLR8Choice) from do
          let res ← asAsync (Runtime.selectOwner
            (Runtime.SelectArm.submitted sSock armSock)
            [Runtime.SelectArm.submitted sMail armMail,
             Runtime.SelectArm.timer clock (100000 : Std.Time.Millisecond.Offset) OLR8Choice.timer])
          let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
          pure res))
      let _ ← eAsync (joinAwait armedJoin)
      let prePend ← eIO (Runtime.HarnessClock.pending hc)
      let preWcSock ← eIO (Runtime.Submitted.waiterCount sSock)
      let preWcMail ← eIO (Runtime.Submitted.waiterCount sMail)
      let preArmed ← eBase (Mpsc.ownerArmed q)
      eIO do
        r.put "aPreWcSock" (natText preWcSock)
        r.put "aPreWcMail" (natText preWcMail)
        r.put "aPrePend" (natText prePend)
        r.put "aPreArmed" (boolText preArmed)
      eIO (touchMarker workDir "a_go")
      let selRes ← eAsync (Task.Async.await child)
      let contN ← eIO (show IO Nat from contCell.atomically do get)
      let wcS ← eIO (Runtime.Submitted.waiterCount sSock)
      let wcM ← eIO (Runtime.Submitted.waiterCount sMail)
      let pend ← eIO (Runtime.HarnessClock.pending hc)
      eIO do
        r.put "aWinner" (olr8Winner selRes)
        putReadinessNet r "aSnap" (olr8Snapshot selRes)
        r.put "aCont" (natText contN)
        r.put "aWcSock" (natText wcS)
        r.put "aWcMail" (natText wcM)
        r.put "aPend" (natText pend))
    let (bytes, ek) ← recvAsyncLoop pc 64 olr8a.size ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "aRecv" bytes ek)
    Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← cleanQSafe q reg
      pure ())
    pure (.ok ())
  let bodyB : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let armedJoin ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
    let base := Runtime.HarnessClock.clock hc
    let clock : Runtime.Clock :=
      { base with
        scheduleCancel := fun d cancel fire onCancel => do
          let retire ← base.scheduleCancel d cancel fire onCancel
          let _ ← Task.Join.resolveFirst? armedJoin (ownerLanePush e0 0) ()
          pure retire }
    let qr ← Runtime.Pinned.awaitTask (asAsync (makeWakeQueue e0))
    let (q, reg) ← match qr with
      | .ok v => pure v
      | .error e => throw e
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let readOp : Task.Async (Except LeanIn.Net.Error PinnedConnReadiness) :=
        asAsync (Runtime.PinnedConn.readinessAsync pc' 64)
      let sSock ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      let sMail ← needSlot (← armCapture (Runtime.Submitted.start (Mpsc.awaitOwner q)))
      let armSock : Except LeanIn.Net.Error PinnedConnReadiness → OLR8Choice :=
        fun res => OLR8Choice.readiness res
      let armMail : OwnerReady → OLR8Choice := fun rr => OLR8Choice.mail rr
      let contCell ← eIO (Std.Mutex.new (0 : Nat))
      let child ← eAsync (Task.Async.spawn
        (show Task.Async (Except OwnerArmRefusal OLR8Choice) from do
          let res ← asAsync (Runtime.selectOwner
            (Runtime.SelectArm.submitted sSock armSock)
            [Runtime.SelectArm.submitted sMail armMail,
             Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) OLR8Choice.timer])
          let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
          pure res))
      let _ ← eAsync (joinAwait armedJoin)
      let prePend ← eIO (Runtime.HarnessClock.pending hc)
      let preWcSock ← eIO (Runtime.Submitted.waiterCount sSock)
      let preWcMail ← eIO (Runtime.Submitted.waiterCount sMail)
      let preArmed ← eBase (Mpsc.ownerArmed q)
      eIO do
        r.put "bPreWcSock" (natText preWcSock)
        r.put "bPreWcMail" (natText preWcMail)
        r.put "bPrePend" (natText prePend)
        r.put "bPreArmed" (boolText preArmed)
      let adv ← eIO (Runtime.HarnessClock.advance hc)
      eIO (r.put "bAdvanced" (boolText adv))
      let selRes ← eAsync (Task.Async.await child)
      let contN ← eIO (show IO Nat from contCell.atomically do get)
      let pendPost ← eIO (Runtime.HarnessClock.pending hc)
      let wcSockPost ← eIO (Runtime.Submitted.waiterCount sSock)
      let wcMailPost ← eIO (Runtime.Submitted.waiterCount sMail)
      eIO do
        r.put "bWinner" (olr8Winner selRes)
        r.put "bCont" (natText contN)
        r.put "bPendPost" (natText pendPost)
        r.put "bWcSockPost" (natText wcSockPost)
        r.put "bWcMailPost" (natText wcMailPost)
      eIO (touchMarker workDir "b_go")
      let rearm ← eAsync (asAsync (Runtime.selectOwner
        (Runtime.SelectArm.submitted sSock armSock) []))
      let rearmWc ← eIO (Runtime.Submitted.waiterCount sSock)
      let rearmTake ← eIO (Runtime.Submitted.take? sSock)
      eIO do
        r.put "bRearmWinner" (olr8Winner rearm)
        putReadinessNet r "bRearmSnap" (olr8Snapshot rearm)
        r.put "bRearmWc" (natText rearmWc)
        r.put "bRearmTake" (optText (fun _ => "some") rearmTake)
      let offerC ← eBase (Mpsc.tryOfferControl q (101 : Nat))
      let offerD ← eBase (Mpsc.tryOffer q (201 : Nat))
      let rearmMail ← eAsync (asAsync (Runtime.selectOwner
        (Runtime.SelectArm.submitted sMail armMail) []))
      let rearmMailTake ← eIO (Runtime.Submitted.take? sMail)
      let tr ← eIO (MpscControl.turn (γ := Nat) (α := Nat) q 8 8 true)
      let _ ← eBase (Mpsc.settleInFlight q (tr.control.length + tr.data.length))
      let drainCtl := match tr.control with | [v] => natText v | _ => "other"
      let drainData := match tr.data with | [v] => natText v | _ => "other"
      eIO do
        r.put "bOfferC" (offerText offerC)
        r.put "bOfferD" (offerText offerD)
        r.put "bRearmMail" (olr8Winner rearmMail)
        r.put "bRearmMailTake" (optText (fun _ => "some") rearmMailTake)
        r.put "bDrainC" (natText tr.control.length)
        r.put "bDrainD" (natText tr.data.length)
        r.put "bDrainCtl" drainCtl
        r.put "bDrainData" drainData)
    let (bytes, ek) ← recvAsyncLoop pc 64 olr8b.size ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "bRecv" bytes ek)
    Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← cleanQSafe q reg
      pure ())
    pure (.ok ())
  let bodyC : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let readOp : Task.Async (Except LeanIn.Net.Error PinnedConnReadiness) :=
        asAsync (Runtime.PinnedConn.readinessAsync pc' 64)
      let slot ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      eIO do
        slotCell.atomically do set (some slot)
        cSlotReady.signal
      let _ ← eAsync (joinAwait foreignDone)
      let armSock : Except LeanIn.Net.Error PinnedConnReadiness → OLR8Choice :=
        fun res => OLR8Choice.readiness res
      let rearm ← eAsync (asAsync (Runtime.selectOwner
        (Runtime.SelectArm.submitted slot armSock) []))
      let take ← eIO (Runtime.Submitted.take? slot)
      eIO do
        r.put "ownerRearmWinner" (olr8Winner rearm)
        putReadinessNet r "ownerRearmSnap" (olr8Snapshot rearm)
        r.put "ownerRearmTake" (optText (fun _ => "some") take))
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res0 ← connectCapture e0 addr bodyA
    let _ ← connectCapture e0 addr bodyB
    let _ ← connectCapture e0 addr bodyC
    eIO (r.put "exit" (connExit res0))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e0 actor
  let e1Body : Task.Async Unit := do
    aIO cSlotReady.wait
    let slot? ← aIO (slotCell.atomically do pure (← get))
    match slot? with
    | some slot =>
        let armSock : Except LeanIn.Net.Error PinnedConnReadiness → OLR8Choice :=
          fun res => OLR8Choice.readiness res
        let res ← asAsync (Runtime.selectOwner (Runtime.SelectArm.submitted slot armSock) [])
        aIO do
          let txt := match res with
            | .ok v => s!"ok:{olr8Winner (.ok v)}"
            | .error e => s!"err:{refusalText e}"
          r.put "foreignRefusal" txt
          let _ ← Task.Join.resolveFirst? foreignDone (ownerLanePush e0 0) ()
          pure ()
    | none =>
        aIO do
          r.put "foreignRefusal" "err:missingSlot"
          let _ ← Task.Join.resolveFirst? foreignDone (ownerLanePush e0 0) ()
          pure ()
  let _ ← Runtime.Spawn.spawnOn e1 0 e1Body
  done.wait
  try
    Runtime.Carriers.stop c0
    Runtime.Carriers.join c0
  catch _ => pure ()
  try
    Runtime.Carriers.stop c1
    Runtime.Carriers.join c1
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR8" olr8Keys)
  return 0

-- =================================================================================================
-- OLR9 — StreamJobOwner composition and worker affinity
-- =================================================================================================

private def olr9Keys : List String := [
  "exit",
  "wwStart", "wwWorker", "wwKind", "wwDetailHasOp",
  "ownerStart", "ownerWorker", "ownerTokenSame", "ownerTid",
  "handlerWorker", "handlerTokenSame", "handlerTid",
  "handlerSnapKind", "handlerSnapReadable", "handlerSnapPending", "handlerSnapHalfClosed",
  "handlerSnapReset", "handlerSnapClosed", "handlerSnapWriteShutdown",
  "handlerResult",
  "bodyRecvHex", "bodyRecvLen", "bodyRecvErrKind", "bodyEof",
  "bodyWorker", "bodyTokenSame", "bodyTid"]

private def runOLR9 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr9Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let pcReady ← Gate.new
  let bodyRelease ← Gate.new
  let bodyDone ← Gate.new
  let addr := Runtime.loopback port
  let connBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    Runtime.PinnedConn.liftIO (α := Unit) do
      pcCell.atomically do set (some pc)
      pcReady.signal
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let _ ← IO.asTask (do
          Gate.wait bodyRelease
          resume (.value ())) _root_.Task.Priority.dedicated
      pure ())
    let lane? ← Runtime.Pinned.awaitTask Task.Async.currentOwnerLane?
    let tid ← Runtime.PinnedConn.liftIO (α := Nat) (do return (← IO.getTID).toNat)
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "bodyWorker" (laneWorkerText lane?)
      r.put "bodyTokenSame" (boolText (laneTokenSame e lane?))
      r.put "bodyTid" (natText tid)
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    let eofText ← pure (if ek == "none" then "eof" else "none")
    Runtime.PinnedConn.liftIO (α := Unit) do
      putBytes r "bodyRecv" bytes ek
      r.put "bodyEof" eofText
      bodyDone.signal
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e addr connBody
    eIO (r.put "exit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  pcReady.wait
  let some pc ← pcCell.atomically do pure (← get)
    | throw (IO.userError "OLR9 setup: pc was not stored")
  -- Worker-0 carrier tid witness control.
  let witnessDone ← Gate.new
  let _ ← (do
    let body : Task.Async Unit := Task.Async.ofIO do
      let tid ← tidNow
      r.put "ownerTid" (natText tid)
      witnessDone.signal
    match ← Runtime.Spawn.spawnOn e 0 body with
    | .ok _ => pure ()
    | .error _ => throw (IO.userError "OLR9 setup: worker-0 witness spawn refused"))
  witnessDone.wait
  let ownerTidText ← r.finding "ownerTid"
  let ctrlDone ← Gate.new
  let controlFlow : Task.Async Unit := do
    -- Wrong-worker StreamJobOwner on worker 1.
    let b1 ← Task.Async.ofIO (Runtime.WorkerBinding.forWorker e 1)
    match b1 with
    | .error _ => Task.Async.ofIO (Gate.signal ctrlDone)
    | .ok binding1 =>
        let wwHandler : Runtime.StreamMailbox.Job Unit String →
            Task.Async (Except IO.Error String) := fun _job => do
          let lane ← Task.Async.currentOwnerLane?
          let res ← netCapture (Runtime.PinnedConn.readinessAsync pc 64)
          Task.Async.ofIO do
            let kind := match res with
              | .ok _ => "ok"
              | .error er => s!"error:{netKind er}"
            let detail := match res with
              | .ok _ => ""
              | .error er => netText er
            r.put "wwWorker" (laneWorkerText lane)
            r.put "wwKind" kind
            r.put "wwDetailHasOp"
              (if (detail.splitOn "PinnedConn.readinessAsync").length > 1 then "yes" else "no")
          pure (.ok "ww")
        let wwStart ← Task.Async.ofIO (Runtime.StreamJobOwner.start binding1 1 wwHandler)
        match wwStart with
        | .error _ =>
            Task.Async.ofIO (r.put "wwStart" "refused")
        | .ok owner1 =>
            Task.Async.ofIO (r.put "wwStart" "ok")
            let sub ← Runtime.StreamJobOwner.submit owner1 ()
            match sub with
            | Runtime.StreamMailbox.SubmitResult.submitted ticket =>
                let _ ← Runtime.StreamMailbox.Ticket.await ticket
                pure ()
            | _ => Task.Async.ofIO (r.put "wwStart" "submit-refused")
            Task.Async.ofIO (Runtime.StreamJobOwner.close owner1)
            let _ ← Runtime.StreamJobOwner.awaitDone owner1
            pure ()
    -- Owner StreamJobOwner on worker 0.
    let b0 ← Task.Async.ofIO (Runtime.WorkerBinding.forWorker e 0)
    match b0 with
    | .error _ => Task.Async.ofIO (Gate.signal ctrlDone)
    | .ok binding0 =>
        let ownerHandler : Runtime.StreamMailbox.Job Unit String →
            Task.Async (Except IO.Error String) := fun _job => do
          let lane ← Task.Async.currentOwnerLane?
          let tid ← Task.Async.ofIO tidNow
          Task.Async.ofIO do
            r.put "handlerWorker" (laneWorkerText lane)
            r.put "handlerTokenSame" (boolText (laneTokenSame e lane))
            r.put "handlerTid" (natText tid)
            touchMarker workDir "send_go"
          let res ← netCapture (Runtime.PinnedConn.readinessAsync pc 64)
          Task.Async.ofIO do
            putReadinessNet r "handlerSnap" res
            match res with
            | .ok _ => r.put "handlerResult" "ok"
            | .error er => r.put "handlerResult" (s!"error:{netKind er}")
            bodyRelease.signal
          match res with
          | .ok _ => pure (.ok "ok")
          | .error er => pure (.error (.userError (netText er)))
        let ownerStart ← Task.Async.ofIO (Runtime.StreamJobOwner.start binding0 1 ownerHandler)
        match ownerStart with
        | .error _ =>
            Task.Async.ofIO (r.put "ownerStart" "refused")
        | .ok owner0 =>
            Task.Async.ofIO do
              r.put "ownerStart" "ok"
              r.put "ownerWorker" (natText (Runtime.StreamJobOwner.worker owner0))
            let sub ← Runtime.StreamJobOwner.submit owner0 ()
            match sub with
            | Runtime.StreamMailbox.SubmitResult.submitted ticket =>
                let res ← Runtime.StreamMailbox.Ticket.await ticket
                match res with
                | .ok _ => Task.Async.ofIO (r.put "handlerResult" "ok")
                | .error _ => pure ()
            | _ => Task.Async.ofIO (r.put "ownerStart" "submit-refused")
            Task.Async.ofIO (Runtime.StreamJobOwner.close owner0)
            let _ ← Runtime.StreamJobOwner.awaitDone owner0
            Task.Async.ofIO (Gate.signal ctrlDone)
  let _ ← Runtime.Spawn.spawnOn e 0 controlFlow
  ctrlDone.wait
  bodyDone.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  let hTid ← r.finding "handlerTid"
  if hTid != ownerTidText then
    r.put "ownerTokenSame" "no"
  else
    r.put "ownerTokenSame" (← r.finding "handlerTokenSame")
  say (← r.line "record:ownerlanereadiness|case=OLR9" olr9Keys)
  return 0

-- =================================================================================================
-- OLR10 — Parked readiness stop/cancel/close first-wins and continuation once
-- =================================================================================================

private def olr10Keys : List String := [
  "exit",
  "aResultKind", "aResultReadable", "aResultPending", "aResultHalfClosed", "aResultReset",
  "aResultClosed", "aResultWriteShutdown",
  "aCont",
  "aObsKind", "aObsReadable", "aObsPending", "aObsHalfClosed", "aObsReset", "aObsClosed",
  "aObsWriteShutdown",
  "aRearmKind", "aRearmReadable", "aRearmPending", "aRearmHalfClosed", "aRearmReset",
  "aRearmClosed", "aRearmWriteShutdown",
  "bResultKind", "bResultReadable", "bResultPending", "bResultHalfClosed", "bResultReset",
  "bResultClosed", "bResultWriteShutdown",
  "bCont",
  "bObsKind", "bObsReadable", "bObsPending", "bObsHalfClosed", "bObsReset", "bObsClosed",
  "bObsWriteShutdown",
  "bContAfter",
  "cResultKind", "cResultReadable", "cResultPending", "cResultHalfClosed", "cResultReset",
  "cResultClosed", "cResultWriteShutdown",
  "cCont",
  "cRearmKind", "cRearmReadable", "cRearmPending", "cRearmHalfClosed", "cRearmReset",
  "cRearmClosed", "cRearmWriteShutdown",
  "cRearmCont"]

private def netResultKind {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _ => "ok"
  | .error e => s!"error:{netKind e}"

private def runOLR10 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr10Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let bodyA : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let closeGo ← Runtime.PinnedConn.liftIO (α := Gate) Gate.new
    let contCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let resultCell ← Runtime.PinnedConn.liftIO
      (α := Std.Mutex (Except LeanIn.Net.Error PinnedConnReadiness))
      (Std.Mutex.new (.error .deadline))
    let _ ← Runtime.Pinned.spawn (do
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        let _ ← IO.asTask (do
            Gate.wait closeGo
            resume (.value ())) _root_.Task.Priority.dedicated
        pure ())
      Runtime.PinnedConn.close pc
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
        (Runtime.PinnedConn.readinessAsync pc' 64).step (fun res cctx => do
          resultCell.atomically do set res
          contCell.atomically do modify (fun n => n + 1)
          k (.ok () : Except IO.Error Unit) cctx) ctx
        touchMarker workDir "a_armed"
        Gate.signal closeGo⟩ : Task.EAsync IO.Error Unit))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let res ← resultCell.atomically do pure (← get)
      let contN ← contCell.atomically do pure (← get)
      putReadinessNet r "aResult" res
      r.put "aCont" (natText contN)
      resume (.value ()))
    let aObs ← observeE pc
    let aRearmRoute ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx =>
        (Runtime.PinnedConn.readinessAsync pc' 64).step
          (fun res cctx => k (.ok res) cctx) ctx⟩ :
        Task.EAsync IO.Error (Except LeanIn.Net.Error PinnedConnReadiness)))
    let aRearm : Except LeanIn.Net.Error PinnedConnReadiness :=
      match aRearmRoute with
      | .ok res => res
      | .error e => .error (.io (toString e))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      putReadinessIO r "aObs" aObs
      putReadinessNet r "aRearm" aRearm
      resume (.value ()))
    pure (.ok ())
  let bodyB : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let armedGate ← Runtime.PinnedConn.liftIO (α := Gate) Gate.new
    let cancelCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex (Option Task.Cancel))
      (Std.Mutex.new none)
    let contCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let resultCell ← Runtime.PinnedConn.liftIO
      (α := Std.Mutex (Except LeanIn.Net.Error PinnedConnReadiness))
      (Std.Mutex.new (.error .deadline))
    let settleJoin ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
    let push := Runtime.sharedPush e
    let extTask ← Runtime.PinnedConn.liftIO (α := _root_.Task (Except IO.Error Unit))
      (IO.asTask (do
        Gate.wait armedGate
        let cancel? ← cancelCell.atomically do pure (← get)
        match cancel? with
        | some cancel =>
            let dummy ← (Task.Join.new : IO (Task.Join Unit))
            let handle : Task.Task Unit := ⟨dummy, cancel⟩
            Task.Task.cancel handle push ()
            Task.Task.cancel handle push ()
        | none => pure ()) _root_.Task.Priority.dedicated)
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
        cancelCell.atomically do set (some ctx.cancel)
        (Runtime.PinnedConn.readinessAsync pc' 64).step (fun res cctx => do
          resultCell.atomically do set res
          contCell.atomically do modify (fun n => n + 1)
          let _ ← Task.Join.resolveFirst? settleJoin (ownerLanePush e 0) ()
          k (.ok () : Except IO.Error Unit) cctx) ctx
        Gate.signal armedGate⟩ : Task.EAsync IO.Error Unit))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do let _ ← IO.wait extTask; pure ())
    let _ ← Runtime.Pinned.awaitTask (joinAwait settleJoin)
    let res ← Runtime.PinnedConn.liftIO (α := Except LeanIn.Net.Error PinnedConnReadiness)
      (resultCell.atomically do pure (← get))
    let contN ← Runtime.PinnedConn.liftIO (α := Nat) (contCell.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      putReadinessNet r "bResult" res
      r.put "bCont" (natText contN)
    let bObs ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "bObs" bObs)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "late_go")
    let cancelOpt ← Runtime.PinnedConn.liftIO (α := Option Task.Cancel)
      (cancelCell.atomically do pure (← get))
    let some cancelTok := cancelOpt
      | throw (IO.userError "OLR10 setup: cancel token was not captured")
    let dummyJoin2 ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
    let handle2 : Task.Task Unit := ⟨dummyJoin2, cancelTok⟩
    Runtime.PinnedConn.liftIO (α := Unit) (Task.Task.cancel handle2 push ())
    let contAfter ← Runtime.PinnedConn.liftIO (α := Nat) (contCell.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "bContAfter" (natText contAfter))
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let resA ← connectCapture e addr bodyA
    let _ ← connectCapture e addr bodyB
    eIO (r.put "exit" (connExit resA))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  -- (c) fresh 1-worker executor owner stop and re-arm with captured owner-lane context.
  let eC : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let carriersC ← Runtime.startCarriers eC 1
  let armedGateC ← Gate.new
  let contCellC ← Std.Mutex.new (0 : Nat)
  let resultCellC ← Std.Mutex.new (.error .deadline : Except LeanIn.Net.Error PinnedConnReadiness)
  let ctxCell ← Std.Mutex.new (none : Option Task.Ctx)
  let pcCellC ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let settleC ← Task.Join.new
  let bodyC : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    Runtime.PinnedConn.liftIO (α := Unit) (pcCellC.atomically do set (some pc))
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
        ctxCell.atomically do set (some ctx)
        (Runtime.PinnedConn.readinessAsync pc' 64).step (fun res cctx => do
          resultCellC.atomically do set res
          contCellC.atomically do modify (fun n => n + 1)
          let _ ← Task.Join.resolveFirst? settleC (ownerLanePush eC 0) ()
          k (.ok () : Except IO.Error Unit) cctx) ctx
        Gate.signal armedGateC⟩ : Task.EAsync IO.Error Unit))
    pure (.ok ())
  let helper : Task.EAsync IO.Error Unit := do
    try
      let _ ← connectCapture eC addr bodyC
      pure ()
    catch _ => pure ()
  let _ ← Runtime.Spawn.spawnCallerLane eC helper
  armedGateC.wait
  let stopTask ← IO.asTask (do Sched.Executor.stop eC; pure ()) _root_.Task.Priority.dedicated
  let _ ← IO.wait stopTask
  let _ ← (do
    for _ in List.range 4000 do
      let c ← contCellC.atomically do pure (← get)
      if c > 0 then break
      pure ())
  let resC ← resultCellC.atomically do pure (← get)
  let contC ← contCellC.atomically do pure (← get)
  putReadinessNet r "cResult" resC
  r.put "cCont" (natText contC)
  let savedCtxOpt ← ctxCell.atomically do pure (← get)
  let pc3Opt ← pcCellC.atomically do pure (← get)
  match savedCtxOpt, pc3Opt with
  | some savedCtx, some pc3 =>
      let rearmResCell ← Std.Mutex.new
        (none : Option (Except LeanIn.Net.Error PinnedConnReadiness))
      let rearmContCell ← Std.Mutex.new (0 : Nat)
      (asAsync (Runtime.PinnedConn.readinessAsync pc3 64)).step
        (fun res _ => do
          rearmResCell.atomically do set (some res)
          rearmContCell.atomically do modify (fun n => n + 1)) savedCtx
      let rearmOpt ← rearmResCell.atomically do pure (← get)
      let rearmCont ← rearmContCell.atomically do pure (← get)
      match rearmOpt with
      | some res => putReadinessNet r "cRearm" res
      | none => putReadinessNet r "cRearm" (.error .deadline)
      r.put "cRearmCont" (natText rearmCont)
  | _, _ =>
      putReadinessNet r "cRearm" (.error .deadline)
      r.put "cRearmCont" "0"
  try
    Runtime.Carriers.stop carriersC
    Runtime.Carriers.join carriersC
  catch _ => pure ()
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR10" olr10Keys)
  return 0

-- =================================================================================================
-- OLR11 — Foreign/unbound refusal for both new operations, no shared fallback
-- =================================================================================================

private def olr11ObserveKindDetail (pc : Runtime.PinnedConn) :
    Runtime.Pinned (String × String) := do
  let res ← Runtime.Pinned.handle
    (do let s ← Runtime.PinnedConn.observeReadiness pc; pure (Except.ok s))
    (fun e => pure (Except.error e))
  match res with
  | .ok _ => pure ("ok", "ok")
  | .error e => pure (s!"error:{errorKind e}", errorText e)

private def olr11ReadKindDetail (r : Rec) (readKey detailKey : String)
    (res : Option (Except LeanIn.Net.Error PinnedConnReadiness)) : IO Unit := do
  match res with
  | some (.ok _) =>
      r.put readKey "ok"
      r.put detailKey "ok"
  | some (.error e) =>
      r.put readKey s!"error:{netKind e}"
      r.put detailKey (netText e)
  | none =>
      r.put readKey "parked"
      r.put detailKey "parked"

private def olr11Keys : List String := [
  "exit",
  "foreignObs", "foreignDetail", "foreignRead", "foreignDetail2", "sharedPushes",
  "wrongWorkerObs", "wrongWorkerDetail", "wrongWorkerRead", "wrongWorkerDetail2",
  "unboundRead", "unboundDetail", "unboundPushes",
  "preKind", "preReadable", "prePending", "preHalfClosed", "preReset", "preClosed",
  "preWriteShutdown",
  "afterRefusalKind", "afterRefusalReadable", "afterRefusalPending", "afterRefusalHalfClosed",
  "afterRefusalReset", "afterRefusalClosed", "afterRefusalWriteShutdown",
  "ownerObsKind", "ownerObsReadable", "ownerObsPending", "ownerObsHalfClosed", "ownerObsReset",
  "ownerObsClosed", "ownerObsWriteShutdown",
  "ownerReadKind", "ownerReadReadable", "ownerReadPending", "ownerReadHalfClosed",
  "ownerReadReset", "ownerReadClosed", "ownerReadWriteShutdown",
  "ownerRecvHex", "ownerRecvLen", "ownerRecvErrKind",
  "ownerStateClosed", "ownerStateWriteShutdown", "ownerStatePeerClosed", "ownerStatePeerReset"]

private def runOLR11 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr11Keys
  let e0 : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let e1 : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let c0 ← Runtime.startCarriers e0 2
  let c1 ← Runtime.startCarriers e1 1
  let done ← Gate.new
  let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let pcStored ← Gate.new
  let wrongDone ← Gate.new
  let e1Done ← Gate.new
  let checksDone ← Gate.new
  let addr := Runtime.loopback port
  let body0 : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    Runtime.PinnedConn.liftIO (α := Unit) do
      pcCell.atomically do set (some pc)
      pcStored.signal
    let pre ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "pre" pre)
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let _ ← IO.asTask (do
          checksDone.wait
          resume (.value ())) _root_.Task.Priority.dedicated
      pure ())
    let after ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "afterRefusal" after)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "owner_go")
    let ownerRead ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "ownerRead" ownerRead)
    let ownerObs ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "ownerObs" ownerObs)
    let (bytes, ek) ← recvAsyncLoop pc 64 olr11Payload.size ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "ownerRecv" bytes ek)
    let stRes ← stateE pc
    Runtime.PinnedConn.liftIO (α := Unit) do
      match stRes with
      | .ok st => putState r "ownerState" st
      | .error e =>
          r.put "ownerStateClosed" s!"error:{errorKind e}"
    pure (.ok ())
  let actor0 : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e0 addr body0
    eIO (r.put "exit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e0 actor0
  pcStored.wait
  let some pc0 ← pcCell.atomically do pure (← get)
    | throw (IO.userError "OLR11 setup: pc0 was not stored")
  -- e1 worker 0: foreign owner lane refusals.
  let e1Body : Runtime.Pinned Unit := do
    let (obsKind, obsDetail) ← olr11ObserveKindDetail pc0
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "foreignObs" obsKind
      r.put "foreignDetail" obsDetail
    let orig ← Runtime.Pinned.awaitTask captureCtx
    let counter ← Runtime.Pinned.liftIO (α := AtomicUInt64) (AtomicUInt64.new 0)
    let wrapPush (p : Task.Item → BaseIO Unit) : Task.Item → BaseIO Unit := fun it => do
      let _ ← AtomicUInt64.fetchAddRelaxed counter 1
      p it
    let wrappedOwnerWake : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
      fun n it => do
        let _ ← AtomicUInt64.fetchAddRelaxed counter 1
        match orig.ownerWake with
        | some f => f n it
        | none => pure .refused
    let proxyCtx : Task.Ctx :=
      { orig with
        resume := wrapPush orig.resume
        routeAt := fun n => wrapPush (orig.routeAt n)
        resumeShared := wrapPush orig.resumeShared
        ownerWake := some wrappedOwnerWake }
    let resOpt ← Runtime.PinnedConn.liftIO (α := Option (Except LeanIn.Net.Error PinnedConnReadiness))
      (runWithCtxVal proxyCtx (asAsync (Runtime.PinnedConn.readinessAsync pc0 64)))
    let pushes ← Runtime.PinnedConn.liftIO (α := Nat)
      (do let raw ← (liftM (AtomicUInt64.loadAcquire counter) : IO UInt64); pure raw.toNat)
    Runtime.PinnedConn.liftIO (α := Unit) do
      olr11ReadKindDetail r "foreignRead" "foreignDetail2" resOpt
      r.put "sharedPushes" (natText pushes)
      e1Done.signal
  let _ ← Runtime.Spawn.spawnOn e1 0 (do
    let er ← asAsync (Runtime.Pinned.startOn e1 0 e1Body)
    match er with
    | .ok entry =>
        let _ ← Runtime.PinnedEntry.await entry
        pure ()
    | .error _ =>
        aIO do
          r.put "foreignObs" "error:setup"
          e1Done.signal)
  -- e0 worker 1: wrong-worker connection body refusals.
  let body1 : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc1 => do
    let (obsKind, obsDetail) ← olr11ObserveKindDetail pc0
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "wrongWorkerObs" obsKind
      r.put "wrongWorkerDetail" obsDetail
    let orig ← Runtime.Pinned.awaitTask captureCtx
    let counter ← Runtime.PinnedConn.liftIO (α := AtomicUInt64) (AtomicUInt64.new 0)
    let wrapPush (p : Task.Item → BaseIO Unit) : Task.Item → BaseIO Unit := fun it => do
      let _ ← AtomicUInt64.fetchAddRelaxed counter 1
      p it
    let wrappedOwnerWake : Nat → Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
      fun n it => do
        let _ ← AtomicUInt64.fetchAddRelaxed counter 1
        match orig.ownerWake with
        | some f => f n it
        | none => pure .refused
    let proxyCtx : Task.Ctx :=
      { orig with
        resume := wrapPush orig.resume
        routeAt := fun n => wrapPush (orig.routeAt n)
        resumeShared := wrapPush orig.resumeShared
        ownerWake := some wrappedOwnerWake }
    let resOpt ← Runtime.PinnedConn.liftIO (α := Option (Except LeanIn.Net.Error PinnedConnReadiness))
      (runWithCtxVal proxyCtx (asAsync (Runtime.PinnedConn.readinessAsync pc0 64)))
    let pushes ← Runtime.PinnedConn.liftIO (α := Nat)
      (do let raw ← (liftM (AtomicUInt64.loadAcquire counter) : IO UInt64); pure raw.toNat)
    Runtime.PinnedConn.liftIO (α := Unit) do
      olr11ReadKindDetail r "wrongWorkerRead" "wrongWorkerDetail2" resOpt
      r.put "sharedPushes" (natText pushes)
      wrongDone.signal
    pure (.ok ())
  let actor1 : Task.EAsync IO.Error Unit := do
    let _ ← connectCapture e0 addr body1
    pure ()
  let _ ← Runtime.Spawn.spawnOn e0 1 actor1
  -- Unbound context direct step on readinessAsync pc0.
  let unboundPushes ← AtomicUInt64.new 0
  let cancelTok ← Task.Cancel.new
  let wrapPush (p : Task.Item → BaseIO Unit) : Task.Item → BaseIO Unit := fun it => do
    let _ ← AtomicUInt64.fetchAddRelaxed unboundPushes 1
    p it
  let unboundCtx := Task.Ctx.unbound cancelTok (wrapPush (Runtime.sharedPush e0))
  let unboundRes ← runWithCtxVal unboundCtx
    (show Task.Async (Except LeanIn.Net.Error PinnedConnReadiness) from
      asAsync (Runtime.PinnedConn.readinessAsync pc0 64))
  let uRaw ← (liftM (AtomicUInt64.loadAcquire unboundPushes) : IO UInt64)
  let uPushes := uRaw.toNat
  olr11ReadKindDetail r "unboundRead" "unboundDetail" unboundRes
  r.put "unboundPushes" (natText uPushes)
  wrongDone.wait
  e1Done.wait
  checksDone.signal
  done.wait
  try
    Runtime.Carriers.stop c0
    Runtime.Carriers.join c0
  catch _ => pure ()
  try
    Runtime.Carriers.stop c1
    Runtime.Carriers.join c1
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR11" olr11Keys)
  return 0

-- =================================================================================================
-- OLR12 — readEvent/state sticky flags stay readEvent-only; readEvent unchanged
-- =================================================================================================

private def olr12Keys : List String := [
  "exit",
  "hFirstKind", "hFirstReadable", "hFirstPending", "hFirstHalfClosed", "hFirstReset",
  "hFirstClosed", "hFirstWriteShutdown",
  "hState1Closed", "hState1WriteShutdown", "hState1PeerClosed", "hState1PeerReset",
  "hRecvHex", "hRecvLen", "hRecvErrKind",
  "hHalfKind", "hHalfReadable", "hHalfPending", "hHalfHalfClosed", "hHalfReset", "hHalfClosed",
  "hHalfWriteShutdown",
  "hState2Closed", "hState2WriteShutdown", "hState2PeerClosed", "hState2PeerReset",
  "hEv", "hEv2",
  "hState3Closed", "hState3WriteShutdown", "hState3PeerClosed", "hState3PeerReset",
  "rResetKind", "rResetReadable", "rResetPending", "rResetHalfClosed", "rResetReset",
  "rResetClosed", "rResetWriteShutdown",
  "rState1Closed", "rState1WriteShutdown", "rState1PeerClosed", "rState1PeerReset",
  "rAfterKind", "rAfterReadable", "rAfterPending", "rAfterHalfClosed", "rAfterReset",
  "rAfterClosed", "rAfterWriteShutdown",
  "eEv1", "eEv1Hex", "eEv1Len", "eEv1ErrKind", "eEv2",
  "eStateClosed", "eStateWriteShutdown", "eStatePeerClosed", "eStatePeerReset",
  "rEv",
  "rState2Closed", "rState2WriteShutdown", "rState2PeerClosed", "rState2PeerReset"]

private def runOLR12 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new olr12Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let halfBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let hFirst ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "hFirst" hFirst)
    let st1 ← stateE pc; Runtime.PinnedConn.liftIO (α := Unit) (putState r "hState1" (match st1 with | .ok s => s | .error _ => {}))
    let (bytes, ek) ← recvAsyncLoop pc 64 0 ByteArray.empty
    Runtime.PinnedConn.liftIO (α := Unit) (putBytes r "hRecv" bytes ek)
    let hHalf ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "hHalf" hHalf)
    let st2 ← stateE pc; Runtime.PinnedConn.liftIO (α := Unit) (putState r "hState2" (match st2 with | .ok s => s | .error _ => {}))
    let ev1 ← readEventOnce pc 64
    let ev2 ← readEventOnce pc 64
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "hEv" (resultEventText netKind ev1)
      r.put "hEv2" (resultEventText netKind ev2)
    let st3 ← stateE pc; Runtime.PinnedConn.liftIO (α := Unit) (putState r "hState3" (match st3 with | .ok s => s | .error _ => {}))
    pure (.ok ())
  let resetBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "reset_arm")
    let rReset ← readinessAsyncE pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessNet r "rReset" rReset)
    let st1 ← stateE pc; Runtime.PinnedConn.liftIO (α := Unit) (putState r "rState1" (match st1 with | .ok s => s | .error _ => {}))
    let rAfter ← observeE pc
    Runtime.PinnedConn.liftIO (α := Unit) (putReadinessIO r "rAfter" rAfter)
    pure (.ok ())
  let evBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let ev1 ← readEventOnce pc 64
    let ev2 ← readEventOnce pc 64
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "eEv1" (resultEventText netKind ev1)
      r.put "eEv1Hex" (hexBytes (eventHex ev1))
      r.put "eEv1Len" (natText (eventLen ev1))
      r.put "eEv1ErrKind" (eventErrKind ev1)
      r.put "eEv2" (resultEventText netKind ev2)
    let st ← stateE pc; Runtime.PinnedConn.liftIO (α := Unit) (putState r "eState" (match st with | .ok s => s | .error _ => {}))
    pure (.ok ())
  let reset2Body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "reset2_arm")
    let ev ← readEventOnce pc 64
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "rEv" (resultEventText netKind ev))
    let st ← stateE pc; Runtime.PinnedConn.liftIO (α := Unit) (putState r "rState2" (match st with | .ok s => s | .error _ => {}))
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res0 ← connectCapture e addr halfBody
    let _ ← connectCapture e addr resetBody
    let _ ← connectCapture e addr evBody
    let _ ← connectCapture e addr reset2Body
    eIO (r.put "exit" (connExit res0))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR12" olr12Keys)
  return 0

-- =================================================================================================
-- OLR13 — No-blocking/no-pool inline ordering (runtime part)
-- =================================================================================================

private def olr13Keys : List String := [
  "exit", "obsBefore", "obsAfter", "obsAfterAwait",
  "obsSnapKind", "obsSnapReadable", "obsSnapPending", "obsSnapHalfClosed", "obsSnapReset",
  "obsSnapClosed", "obsSnapWriteShutdown"]

private def runOLR13 (port : UInt16) (_workDir : String) : IO UInt32 := do
  let r ← Rec.new olr13Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let counter ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let child ← Runtime.Pinned.spawn (do
      Runtime.PinnedConn.liftIO (α := Unit) (counter.atomically do modify (fun n => n + 1))
      pure ())
    let snap1 ← observeE pc
    let obsBefore ← Runtime.PinnedConn.liftIO (α := Nat) (counter.atomically do pure (← get))
    let snap2 ← observeE pc
    let obsAfter ← Runtime.PinnedConn.liftIO (α := Nat) (counter.atomically do pure (← get))
    let _ := snap1
    let _ ← Runtime.Pinned.await child
    let obsAfterAwait ← Runtime.PinnedConn.liftIO (α := Nat) (counter.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "obsBefore" (natText obsBefore)
      r.put "obsAfter" (natText obsAfter)
      r.put "obsAfterAwait" (natText obsAfterAwait)
      putReadinessIO r "obsSnap" snap2
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e (Runtime.loopback port) body
    eIO (r.put "exit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:ownerlanereadiness|case=OLR13" olr13Keys)
  return 0

private def runScenario (id portText workDir : String) : IO UInt32 := do
  let port := (portText.toNat?.getD 0).toUInt16
  match id with
  | "OLR1" => runOLR1 port workDir
  | "OLR2" => runOLR2 port workDir
  | "OLR3" => runOLR3 port workDir
  | "OLR4" => runOLR4 port workDir
  | "OLR5" => runOLR5 port workDir
  | "OLR6" => runOLR6 port workDir
  | "OLR7" => runOLR7 port workDir
  | "OLR8" => runOLR8 port workDir
  | "OLR9" => runOLR9 port workDir
  | "OLR10" => runOLR10 port workDir
  | "OLR11" => runOLR11 port workDir
  | "OLR12" => runOLR12 port workDir
  | "OLR13" => runOLR13 port workDir
  | _ =>
      IO.eprintln s!"usage: ownerLaneReadiness <OLR1|...|OLR13> <port> <workdir>"
      return 2

end OwnerLaneReadinessContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id, port, workDir] =>
      match id with
      | "OLR1" | "OLR2" | "OLR3" | "OLR4" | "OLR5" | "OLR6" | "OLR7" | "OLR8" | "OLR9"
      | "OLR10" | "OLR11" | "OLR12" | "OLR13" =>
          IO.println "owner-lane-readiness-contract driver"
          (← IO.getStdout).flush
          try
            OwnerLaneReadinessContract.runScenario id port workDir
          catch err =>
            IO.println s!"record:ownerlanereadiness|case={id}|setupError={OwnerLaneReadinessContract.errorKind err}:{OwnerLaneReadinessContract.errorText err}"
            (← IO.getStdout).flush
            return 2
      | _ =>
          IO.eprintln s!"usage: ownerLaneReadiness <OLR1|...|OLR13> <port> <workdir>"
          return 2
  | _ =>
      IO.eprintln s!"usage: ownerLaneReadiness <OLR1|...|OLR13> <port> <workdir>"
      return 2
