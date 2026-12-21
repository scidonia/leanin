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

private abbrev RecvOutcome := Except LeanIn.Net.Error (Option (Option ByteArray))

private def recordOutcome (rec : Rec) (pfx : String) (r : RecvOutcome) : IO Unit := do
  match r with
  | .ok (some (some bytes)) =>
      Rec.put rec (pfx ++ "Class") "data"
      Rec.put rec (pfx ++ "Hex") (hexBytes bytes)
      Rec.put rec (pfx ++ "Len") (toString bytes.size)
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | .ok (some none) =>
      Rec.put rec (pfx ++ "Class") "eof"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | .ok none =>
      Rec.put rec (pfx ++ "Class") "none"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | .error e =>
      Rec.put rec (pfx ++ "Class") "error"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") (netTag e)
      Rec.put rec (pfx ++ "ErrDetailLen") (toString (netDetail e).toUTF8.size)

private def exitTag {α : Type} (r : Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)) : String :=
  match r with
  | .ok (.done _) => "done"
  | .ok (.lost _) => "lost"
  | .error _      => "refused"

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
        throw (IO.userError "OWN2: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN2: route published no port")
  pure { port := port, task := task }

private def readMetric0 (e : Sched.Executor LeanIn.Task.Item 256) : IO (Option Nat) := do
  match ← Sched.Executor.metrics e with
  | some ms =>
      pure (match listAt? (ms.map (fun c => c.tid.toNat)) 0 with
        | some t => some t
        | none   => none)
  | none => pure none

private def mkCtx (e : Sched.Executor LeanIn.Task.Item 256) (tok : LeanIn.Task.Cancel) :
    LeanIn.Task.Ctx :=
  LeanIn.Task.Ctx.at tok
    (fun _ it => Runtime.sharedPush e it)
    (Runtime.sharedPush e)
    (fun n it => Sched.Executor.tryPushPinnedRaw e n it)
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

private def stepConnect {α : Type}
    (e : Sched.Executor LeanIn.Task.Item 256)
    (addr : Std.Net.SocketAddress)
    (ctx : LeanIn.Task.Ctx)
    (body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α))
    (onResult : ConnResult α → IO Unit) :
    IO (LeanIn.Task.Join (ConnResult α) × LeanIn.Task.Join Unit) := do
  let cell ← LeanIn.Task.Join.new
  let readyCell ← LeanIn.Task.Join.new
  let wrapped : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α) := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← LeanIn.Task.Join.resolveFirst? readyCell (Runtime.sharedPush e) ()
      pure ())
    body pc
  (Runtime.connectPinned e addr (5000 : UInt32) wrapped).step
    (fun res _ => do
      onResult res
      let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
      pure ())
    ctx
  pure (cell, readyCell)

private def stepConnectReady {α : Type}
    (e : Sched.Executor LeanIn.Task.Item 256)
    (addr : Std.Net.SocketAddress)
    (ctx : LeanIn.Task.Ctx)
    (body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α))
    (onResult : ConnResult α → IO Unit) :
    LeanIn.Task.Async (LeanIn.Task.Join (ConnResult α)) := do
  let (connCell, readyCell) ← LeanIn.Task.Async.ofIO (stepConnect e addr ctx body onResult)
  let _ ← awaitJoin readyCell
  pure connCell

private def awaitHelper (h : _root_.Task (Except IO.Error Unit)) (what : String) : IO Unit := do
  match ← IO.wait h with
  | .ok () => pure ()
  | .error e => throw (IO.userError s!"{what}: helper failed: {errorText e}")

private def makeStop : IO (LeanIn.Task.Join Unit × LeanIn.Task.Cancel) := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  pure (cell, token)

private def installHarness (hc : Runtime.HarnessClock) : IO Unit := do
  let clock := Runtime.HarnessClock.clock hc
  let cancel ← LeanIn.Task.Cancel.new
  let retire ← clock.scheduleCancel (600000 : Std.Time.Millisecond.Offset) cancel (pure ()) (pure ())
  retire

private def checkWrite (slot : UInt32) (payload : String) (what : String) : IO Unit := do
  let ok ← peerWrite slot payload
  if ok != 1 then
    throw (IO.userError s!"{what}: peer write failed")

private def nextSlot (slotRef : IO.Ref Nat) : IO UInt32 := do
  let s ← slotRef.modifyGet fun n => (n, n + 1)
  pure s.toUInt32

-- OWN2a: direct default-control short data, late-data fence, one settlement, owner-lane continuation.
private def runOWN2a : IO UInt32 := do
  let rec ← Rec.new [
    ("ownerTid", "none"), ("callerTid", "none"), ("resumeTid1", "none"),
    ("resumeTid2", "none"), ("dataClass", "none"), ("dataHex", ""), ("dataLen", "0"),
    ("dataSize", "64"), ("dataCount", "0"), ("lateClass", "none"), ("lateHex", ""),
    ("lateLen", "0"), ("lateCount", "0"), ("firstCountAfterLate", "0"),
    ("exit", "none"), ("done", "1")]
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN2a: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let firstDone ← Event.new
  let lateGate ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let t ← tidNow
      Rec.put rec "ownerTid" (toString t)
      pure ())
    let r1 ← Runtime.PinnedConn.recvWithPinned pc clock
      { size := 64, deadline := none, stop := none }
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let t ← tidNow
      Rec.put rec "resumeTid1" (toString t)
      recordOutcome rec "data" r1
      Rec.put rec "dataSize" "64"
      let _ ← bump rec "dataCount" 1
      Event.signal firstDone
      pure ())
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait lateGate)
    let r2 ← Runtime.PinnedConn.recvWithPinned pc clock
      { size := 64, deadline := none, stop := none }
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let t ← tidNow
      Rec.put rec "resumeTid2" (toString t)
      recordOutcome rec "late" r2
      let _ ← bump rec "lateCount" 1
      let fc ← Rec.finding rec "dataCount"
      Rec.put rec "firstCountAfterLate" fc
      pure ())
    pure (.ok ())
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (Rec.put rec "callerTid" (toString ctid))
    let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let connCell ← (stepConnectReady e addr ctx body (fun res => Rec.put rec "exit" (exitTag res)))
    LeanIn.Task.Async.ofIO (checkWrite 0 "own2a-short" "OWN2a short")
    let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
        Event.wait firstDone
        checkWrite 0 "own2a-late" "OWN2a late"
        Event.signal lateGate
        pure ()) _root_.Task.Priority.dedicated)
    let _ ← awaitJoin connCell
    LeanIn.Task.Async.ofIO (do
      awaitHelper helper "OWN2a"
      let _ ← peerClose 0
      Sched.Executor.stop e
      pure ())
    pure ()
  Runtime.runFresh e caller
  emitRecord rec "OWN2a" [
    "ownerTid", "callerTid", "resumeTid1", "resumeTid2",
    "dataClass", "dataHex", "dataLen", "dataSize", "dataCount",
    "lateClass", "lateHex", "lateLen", "lateCount", "firstCountAfterLate",
    "exit", "done"]
  pure 0

-- OWN2b: direct clean EOF and reset/io error, owner-lane continuation.
private def runOWN2b : IO UInt32 := do
  let rec ← Rec.new [
    ("callerTid", "none"), ("eofOwnerTid", "none"), ("eofResumeTid", "none"),
    ("eofClass", "none"), ("eofErrKind", "none"), ("eofCount", "0"), ("eofExit", "none"),
    ("resetOwnerTid", "none"), ("resetResumeTid", "none"), ("resetClass", "none"),
    ("resetErrKind", "none"), ("resetErrDetailLen", "0"), ("resetCount", "0"),
    ("resetExit", "none"), ("done", "1")]
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN2b: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (Rec.put rec "callerTid" (toString ctid))
    -- Episode 1: clean EOF.
    let eofCtxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let eofCtx := mkCtx e eofCtxTok
    let eofBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "eofOwnerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      pure (.ok r)
    let eofCell ← (stepConnectReady e addr eofCtx eofBody (fun res => do
        let t ← tidNow
        Rec.put rec "eofResumeTid" (toString t)
        Rec.put rec "eofExit" (exitTag res)
        match res with
        | .ok (.done r) =>
            recordOutcome rec "eof" r
            let _ ← bump rec "eofCount" 1
            pure ()
        | _ => pure ()))
    LeanIn.Task.Async.ofIO (do
      let ok ← peerShutdown 0
      if ok != 1 then throw (IO.userError "OWN2b: peer shutdown failed")
      pure ())
    let _ ← awaitJoin eofCell
    -- Episode 2: SO_LINGER reset read error.
    let resetCtxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let resetCtx := mkCtx e resetCtxTok
    let resetBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "resetOwnerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      pure (.ok r)
    let resetCell ← (stepConnectReady e addr resetCtx resetBody (fun res => do
        let t ← tidNow
        Rec.put rec "resetResumeTid" (toString t)
        Rec.put rec "resetExit" (exitTag res)
        match res with
        | .ok (.done r) =>
            recordOutcome rec "reset" r
            let _ ← bump rec "resetCount" 1
            pure ()
        | _ => pure ()))
    LeanIn.Task.Async.ofIO (do
      let ok ← peerAbort 1
      if ok != 1 then throw (IO.userError "OWN2b: peer abort failed")
      pure ())
    let _ ← awaitJoin resetCell
    LeanIn.Task.Async.ofIO (do
      let _ ← peerClose 0
      let _ ← peerClose 1
      Sched.Executor.stop e
      pure ())
    pure ()
  Runtime.runFresh e caller
  emitRecord rec "OWN2b" [
    "callerTid", "eofOwnerTid", "eofResumeTid",
    "eofClass", "eofErrKind", "eofCount", "eofExit",
    "resetOwnerTid", "resetResumeTid", "resetClass",
    "resetErrKind", "resetErrDetailLen", "resetCount",
    "resetExit", "done"]
  pure 0

-- OWN2c: foreign owner-lane refusal at the public boundary, owner bytes preserved.
private def runOWN2c : IO UInt32 := do
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"), ("foreignCallerTid", "none"),
    ("foreignBodyTid", "none"), ("foreignSettlement", "none"),
    ("foreignClass", "none"), ("foreignErrKind", "none"), ("foreignErrDetailLen", "0"),
    ("foreignCount", "0"), ("peerSlotClosed", "0"), ("ownerResumeTid", "none"),
    ("ownerClass", "none"), ("ownerHex", ""), ("ownerLen", "0"), ("ownerSize", "64"),
    ("ownerCount", "0"), ("done", "1")]
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc1 ← Runtime.HarnessClock.new
  let clock1 := Runtime.HarnessClock.clock hc1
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
    let r ← Runtime.PinnedConn.recvWithPinned pc clock1
      { size := 64, deadline := none, stop := none }
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let t ← tidNow
      Rec.put rec "ownerResumeTid" (toString t)
      recordOutcome rec "owner" r
      Rec.put rec "ownerSize" "64"
      let _ ← bump rec "ownerCount" 1
      Event.signal ownerDone
      pure ())
    pure ()
  let route ← startRoute e1 ownerBody
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then throw (IO.userError "OWN2c: peer connect failed")
  checkWrite slot "own2c-keep" "OWN2c queued owner payload"
  Event.wait pcReady
  let some pc ← pcCell.atomically do pure (← get)
    | throw (IO.userError "OWN2c: handler recorded no PinnedConn")
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc2 ← Runtime.HarnessClock.new
  let clock2 := Runtime.HarnessClock.clock hc2
  let foreignCaller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (Rec.put rec "foreignCallerTid" (toString ctid))
    let foreignBody : Runtime.Pinned RecvOutcome := do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "foreignBodyTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock2
        { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let _ ← bump rec "foreignCount" 1
        recordOutcome rec "foreign" r
        pure ())
      pure r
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
  let closed ← peerClose slot
  Rec.put rec "peerSlotClosed" (boolBit (closed == 1))
  Sched.Executor.stop e1
  match ← IO.wait route.task with
  | .ok _ => pure ()
  | .error e => throw (IO.userError s!"OWN2c: route task failed: {errorText e}")
  let m0 ← readMetric0 e1
  Rec.put rec "metric0Tid" (optNatText m0)
  emitRecord rec "OWN2c" [
    "ownerTid", "metric0Tid", "foreignCallerTid", "foreignBodyTid",
    "foreignSettlement", "foreignClass", "foreignErrKind", "foreignErrDetailLen",
    "foreignCount", "peerSlotClosed", "ownerResumeTid", "ownerClass", "ownerHex",
    "ownerLen", "ownerSize", "ownerCount", "done"]
  pure 0

-- OWN3a: per-call deadline, swept and scheduled branches, no-deadline timer absence.
private def own3aPrefix (branch : String) (idx : Nat) : String :=
  if branch == "nd" then "ndData"
  else branch ++ (match idx with | 0 => "Data" | 1 => "Eof" | _ => "Stall")

private def runOWN3aBranch (addr : Std.Net.SocketAddress) (branch : String) (swept : Bool)
    (n : Nat) (rec : Rec) (slotRef : IO.Ref Nat) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let caller : LeanIn.Task.Async Unit := do
    (List.range n).forM fun idx => do
      let pfx := own3aPrefix branch idx
      let isStall := branch != "nd" && idx == 2
      let slot32 ← LeanIn.Task.Async.ofIO (nextSlot slotRef)
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      let clock : Runtime.Clock :=
        if swept then { Runtime.HarnessClock.clock hc with swept := true }
        else Runtime.HarnessClock.clock hc
      let controls : Runtime.PinnedRecvControls :=
        if branch == "nd" then
          { size := 64, deadline := none, stop := none }
        else if isStall then
          { size := 64, deadline := some (10 : Std.Time.Millisecond.Offset), stop := none }
        else
          { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := none }
      let resDone ← LeanIn.Task.Async.ofIO Event.new
      let gate ← LeanIn.Task.Async.ofIO Event.new
      let markerCell ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
      let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
        if branch == "sw" then
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (installHarness hc)
          pure ()
        else pure ()
        if branch == "sw" && isStall then
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
            let mc ← LeanIn.Task.Cancel.new
            let mclock := Runtime.HarnessClock.clock hc
            mclock.schedule (10 : Std.Time.Millisecond.Offset) mc (pure ())
            pure ())
          pure ()
        else pure ()
        let r ← Runtime.PinnedConn.recvWithPinned pc clock controls
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordOutcome rec pfx r
          let _ ← bump rec (pfx ++ "Count") 1
          pure ())
        if isStall then
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
            let nc ← LeanIn.Task.Cancel.new
            let mclock := Runtime.HarnessClock.clock hc
            let _ ← mclock.scheduleCancel (5 : Std.Time.Millisecond.Offset) nc
              (do
                let _ ← LeanIn.Task.Join.resolveFirst? markerCell (Runtime.sharedPush e) ()
                pure ())
              (pure ())
            Event.signal resDone
            pure ())
          let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
          pure ()
        else pure ()
        pure (.ok ())
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError s!"OWN3a {pfx}: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec (pfx ++ "PendArmed") (toString (← Runtime.HarnessClock.pending hc)))
      if branch == "nd" then
        LeanIn.Task.Async.ofIO (checkWrite slot32 "own3a-data" s!"OWN3a {pfx}")
      else if isStall then
        LeanIn.Task.Async.ofIO (do
          let moved ← Runtime.HarnessClock.advance hc
          if !moved then throw (IO.userError s!"OWN3a {pfx}: no deadline to advance to"))
      else if idx == 0 then
        LeanIn.Task.Async.ofIO (checkWrite slot32 "own3a-data" s!"OWN3a {pfx}")
      else
        LeanIn.Task.Async.ofIO (do
          let ok ← peerShutdown slot32
          if ok != 1 then throw (IO.userError s!"OWN3a {pfx}: peer shutdown failed"))
      if isStall then
        let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
            Event.wait resDone
            checkWrite slot32 "own3a-late" s!"OWN3a {pfx} late"
            let _ ← Runtime.HarnessClock.advance hc
            Event.signal gate
            pure ()) _root_.Task.Priority.dedicated)
        let _ ← awaitJoin connCell
        LeanIn.Task.Async.ofIO (awaitHelper helper s!"OWN3a {pfx}")
        let _ ← awaitJoin markerCell
        LeanIn.Task.Async.ofIO (do
          Rec.put rec (pfx ++ "PendAfter") (toString (← Runtime.HarnessClock.pending hc))
          let after ← Rec.finding rec (pfx ++ "Count")
          Rec.put rec (pfx ++ "AfterLate") after
          let _ ← peerClose slot32
          pure ())
      else
        let _ ← awaitJoin connCell
        LeanIn.Task.Async.ofIO (do
          Rec.put rec (pfx ++ "PendAfter") (toString (← Runtime.HarnessClock.pending hc))
          let _ ← peerClose slot32
          pure ())
      pure ()
  Runtime.runFresh e caller
  Sched.Executor.stop e

private def runOWN3a : IO UInt32 := do
  let rec ← Rec.new [
    ("swDataClass", "none"), ("swDataHex", ""), ("swDataLen", "0"), ("swDataCount", "0"),
    ("swDataPendArmed", "0"), ("swDataPendAfter", "0"),
    ("swEofClass", "none"), ("swEofCount", "0"), ("swEofPendArmed", "0"), ("swEofPendAfter", "0"),
    ("swStallClass", "none"), ("swStallErrKind", "none"), ("swStallCount", "0"),
    ("swStallPendArmed", "0"), ("swStallPendAfter", "0"), ("swStallAfterLate", "0"),
    ("scDataClass", "none"), ("scDataHex", ""), ("scDataLen", "0"), ("scDataCount", "0"),
    ("scDataPendArmed", "0"), ("scDataPendAfter", "0"),
    ("scEofClass", "none"), ("scEofCount", "0"), ("scEofPendArmed", "0"), ("scEofPendAfter", "0"),
    ("scStallClass", "none"), ("scStallErrKind", "none"), ("scStallCount", "0"),
    ("scStallPendArmed", "0"), ("scStallPendAfter", "0"), ("scStallAfterLate", "0"),
    ("ndDataClass", "none"), ("ndDataHex", ""), ("ndDataLen", "0"), ("ndDataCount", "0"),
    ("ndDataPendArmed", "0"), ("ndDataPendAfter", "0"), ("done", "1")]
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN3a: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let slotRef ← IO.mkRef (0 : Nat)
  runOWN3aBranch addr "sw" true 3 rec slotRef
  runOWN3aBranch addr "sc" false 3 rec slotRef
  runOWN3aBranch addr "nd" false 1 rec slotRef
  emitRecord rec "OWN3a" [
    "swDataClass", "swDataHex", "swDataLen", "swDataCount", "swDataPendArmed", "swDataPendAfter",
    "swEofClass", "swEofCount", "swEofPendArmed", "swEofPendAfter",
    "swStallClass", "swStallErrKind", "swStallCount", "swStallPendArmed", "swStallPendAfter",
    "swStallAfterLate",
    "scDataClass", "scDataHex", "scDataLen", "scDataCount", "scDataPendArmed", "scDataPendAfter",
    "scEofClass", "scEofCount", "scEofPendArmed", "scEofPendAfter",
    "scStallClass", "scStallErrKind", "scStallCount", "scStallPendArmed", "scStallPendAfter",
    "scStallAfterLate",
    "ndDataClass", "ndDataHex", "ndDataLen", "ndDataCount", "ndDataPendArmed", "ndDataPendAfter",
    "done"]
  pure 0

-- OWN3b: caller stop arm ready and parked (token and direct cell), read-win late stop inert.
private def runOWN3b : IO UInt32 := do
  let rec ← Rec.new [
    ("ownerTid", "none"),
    ("tokPendArmed", "0"), ("tokWaiterArmed", "0"), ("tokClass", "none"),
    ("tokErrKind", "none"), ("tokErrDetailLen", "0"), ("tokCount", "0"),
    ("tokWaiterAfterCancel", "0"), ("tokPendAfterCancel", "0"), ("tokPendAfter", "0"),
    ("tokWaiterAfter", "0"), ("tokAfterLate", "0"),
    ("cellPendArmed", "0"), ("cellWaiterArmed", "0"), ("cellWaiterBefore", "0"),
    ("cellClass", "none"), ("cellErrKind", "none"), ("cellErrDetailLen", "0"),
    ("cellCount", "0"), ("cellTokenUnset", "0"), ("cellPendAfter", "0"),
    ("cellWaiterAfter", "0"), ("cellAfterLate", "0"),
    ("readyPendArmed", "0"), ("readyWaiterArmed", "0"), ("readyClass", "none"),
    ("readyErrKind", "none"), ("readyErrDetailLen", "0"), ("readyCount", "0"),
    ("readyTokenSet", "0"), ("readyWaiterDone", "0"), ("readyPendDone", "0"),
    ("rwPendArmed", "0"), ("rwWaiterArmed", "0"), ("rwClass", "none"),
    ("rwHex", ""), ("rwLen", "0"), ("rwSize", "0"), ("rwCount", "0"),
    ("rwPendAfter", "0"), ("rwWaiterAfterResult", "0"), ("rwWaiterAfterStop", "0"),
    ("rwPendDone", "0"), ("rwAfterStop", "0"), ("done", "1")]
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN3b: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let slotRef ← IO.mkRef (0 : Nat)
  -- Episode 0: parked token firing.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let resDone ← Event.new
    let gate ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "tok" r
        let _ ← bump rec "tokCount" 1
        Event.signal resDone
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "tokAfterLate" (← Rec.finding rec "tokCount"))
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3b tok: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "tokPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "tokWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
        Rec.put rec "tokWaiterAfterCancel" (toString (← LeanIn.Task.Join.waiterCount scell))
        Rec.put rec "tokPendAfterCancel" (toString (← Runtime.HarnessClock.pending hc))
        pure ())
      let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
          Event.wait resDone
          checkWrite slot32 "own3b-late" "OWN3b tok late"
          let _ ← Runtime.HarnessClock.advance hc
          Event.signal gate
          pure ()) _root_.Task.Priority.dedicated)
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        awaitHelper helper "OWN3b tok"
        Rec.put rec "tokPendAfter" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "tokWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount scell))
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 1: parked direct cell resolution.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let resDone ← Event.new
    let gate ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "cell" r
        let _ ← bump rec "cellCount" 1
        Event.signal resDone
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "cellAfterLate" (← Rec.finding rec "cellCount"))
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3b cell: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "cellPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "cellWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        Rec.put rec "cellWaiterBefore" (toString (← LeanIn.Task.Join.waiterCount scell))
        LeanIn.Task.Join.resolveFirst scell (Runtime.sharedPush e) ()
        Rec.put rec "cellTokenUnset" (boolBit (!(← LeanIn.Task.Cancel.isSet stoken)))
        pure ())
      let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
          Event.wait resDone
          checkWrite slot32 "own3b-late" "OWN3b cell late"
          let _ ← Runtime.HarnessClock.advance hc
          Event.signal gate
          pure ()) _root_.Task.Priority.dedicated)
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        awaitHelper helper "OWN3b cell"
        Rec.put rec "cellPendAfter" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "cellWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount scell))
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 2: ready firing.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "ready" r
        let _ ← bump rec "readyCount" 1
        pure ())
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ())
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3b ready: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "readyPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "readyWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "readyTokenSet" (boolBit (← LeanIn.Task.Cancel.isSet stoken))
        Rec.put rec "readyWaiterDone" (toString (← LeanIn.Task.Join.waiterCount scell))
        Rec.put rec "readyPendDone" (toString (← Runtime.HarnessClock.pending hc))
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 3: read win, then late stop through both token and cell.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let resDone ← Event.new
    let gate ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "rw" r
        Rec.put rec "rwSize" "64"
        let _ ← bump rec "rwCount" 1
        Event.signal resDone
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3b rw: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "rwPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "rwWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        checkWrite slot32 "own3b-win" "OWN3b rw read payload"
        pure ())
      let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
          Event.wait resDone
          Rec.put rec "rwWaiterAfterResult" (toString (← LeanIn.Task.Join.waiterCount scell))
          Rec.put rec "rwPendAfter" (toString (← Runtime.HarnessClock.pending hc))
          LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
          LeanIn.Task.Join.resolveFirst scell (Runtime.sharedPush e) ()
          Rec.put rec "rwWaiterAfterStop" (toString (← LeanIn.Task.Join.waiterCount scell))
          Rec.put rec "rwPendDone" (toString (← Runtime.HarnessClock.pending hc))
          Rec.put rec "rwAfterStop" (← Rec.finding rec "rwCount")
          Event.signal gate
          pure ()) _root_.Task.Priority.dedicated)
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        awaitHelper helper "OWN3b rw"
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  emitRecord rec "OWN3b" [
    "tokPendArmed", "tokWaiterArmed", "tokClass", "tokErrKind", "tokErrDetailLen",
    "tokCount", "tokWaiterAfterCancel", "tokPendAfterCancel", "tokPendAfter",
    "tokWaiterAfter", "tokAfterLate",
    "cellPendArmed", "cellWaiterArmed", "cellWaiterBefore", "cellClass",
    "cellErrKind", "cellErrDetailLen", "cellCount", "cellTokenUnset", "cellPendAfter",
    "cellWaiterAfter", "cellAfterLate",
    "readyPendArmed", "readyWaiterArmed", "readyClass", "readyErrKind",
    "readyErrDetailLen", "readyCount", "readyTokenSet", "readyWaiterDone", "readyPendDone",
    "rwPendArmed", "rwWaiterArmed", "rwClass", "rwHex", "rwLen", "rwSize", "rwCount",
    "rwPendAfter", "rwWaiterAfterResult", "rwWaiterAfterStop", "rwPendDone", "rwAfterStop",
    "done"]
  pure 0

-- OWN3c: deadline vs stop precedence: ready no timer, stop wins before deadline, deadline wins before stop.
private def runOWN3c : IO UInt32 := do
  let rec ← Rec.new [
    ("readyClass", "none"), ("readyErrKind", "none"), ("readyErrDetailLen", "0"),
    ("readyCount", "0"), ("readyPendArmed", "0"), ("readyWaiterArmed", "0"),
    ("readyPendAfter", "0"), ("readyWaiterAfter", "0"), ("readyAdvanceMoved", "0"),
    ("stopPendArmed", "0"), ("stopWaiterArmed", "0"), ("stopClass", "none"),
    ("stopErrKind", "none"), ("stopErrDetailLen", "0"), ("stopCount", "0"),
    ("stopPendAfterCancel", "0"), ("stopWaiterAfterCancel", "0"), ("stopAdvanceAfter", "0"),
    ("stopAfterLate", "0"),
    ("deadlinePendArmed", "0"), ("deadlineWaiterArmed", "0"), ("deadlineClass", "none"),
    ("deadlineErrKind", "none"), ("deadlineErrDetailLen", "0"), ("deadlineCount", "0"),
    ("deadlinePendAfter", "0"), ("deadlineWaiterAfter", "0"), ("deadlineAdvanceMoved", "0"),
    ("deadlineAfterLate", "0"), ("deadlineAdvanceAfterLate", "0"),
    ("deadlineWaiterAfterStop", "0"), ("deadlineStopCount", "0"), ("done", "1")]
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN3c: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let slotRef ← IO.mkRef (0 : Nat)
  -- Episode 0: ready stop precedes timer arm.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "ready" r
        let _ ← bump rec "readyCount" 1
        pure ())
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ())
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3c ready: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "readyPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "readyWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "readyPendAfter" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "readyWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount scell))
        let moved ← Runtime.HarnessClock.advance hc
        Rec.put rec "readyAdvanceMoved" (boolBit moved)
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 1: stop wins before deadline, late events inert.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "stop" r
        let _ ← bump rec "stopCount" 1
        pure ())
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3c stopFirst: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "stopPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "stopWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
        Rec.put rec "stopPendAfterCancel" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "stopWaiterAfterCancel" (toString (← LeanIn.Task.Join.waiterCount scell))
        let moved ← Runtime.HarnessClock.advance hc
        Rec.put rec "stopAdvanceAfter" (boolBit moved)
        checkWrite slot32 "own3c-late" "OWN3c stopFirst late"
        pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        let count ← Rec.finding rec "stopCount"
        Rec.put rec "stopAfterLate" count
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 2: deadline wins before stop, late events inert.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let resDone ← Event.new
    let gate ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (10 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "deadline" r
        let _ ← bump rec "deadlineCount" 1
        Event.signal resDone
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "deadlineAfterLate" (← Rec.finding rec "deadlineCount"))
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
      let ctx := mkCtx e ctxTok
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          match res with
          | .ok (.done ()) => pure ()
          | _ => throw (IO.userError "OWN3c deadlineFirst: connect did not complete")))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "deadlinePendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "deadlineWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        let moved ← Runtime.HarnessClock.advance hc
        Rec.put rec "deadlineAdvanceMoved" (boolBit moved)
        pure ())
      let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
          Event.wait resDone
          checkWrite slot32 "own3c-late" "OWN3c deadlineFirst late"
          let movedLate ← Runtime.HarnessClock.advance hc
          Rec.put rec "deadlineAdvanceAfterLate" (boolBit movedLate)
          LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
          LeanIn.Task.Join.resolveFirst scell (Runtime.sharedPush e) ()
          Rec.put rec "deadlineWaiterAfterStop" (toString (← LeanIn.Task.Join.waiterCount scell))
          Rec.put rec "deadlineStopCount" (← Rec.finding rec "deadlineCount")
          Event.signal gate
          pure ()) _root_.Task.Priority.dedicated)
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        awaitHelper helper "OWN3c deadlineFirst"
        Rec.put rec "deadlinePendAfter" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "deadlineWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount scell))
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  emitRecord rec "OWN3c" [
    "readyClass", "readyErrKind", "readyErrDetailLen", "readyCount",
    "readyPendArmed", "readyWaiterArmed", "readyPendAfter", "readyWaiterAfter",
    "readyAdvanceMoved",
    "stopPendArmed", "stopWaiterArmed", "stopClass", "stopErrKind", "stopErrDetailLen",
    "stopCount", "stopPendAfterCancel", "stopWaiterAfterCancel", "stopAdvanceAfter",
    "stopAfterLate",
    "deadlinePendArmed", "deadlineWaiterArmed", "deadlineClass", "deadlineErrKind",
    "deadlineErrDetailLen", "deadlineCount", "deadlinePendAfter", "deadlineWaiterAfter",
    "deadlineAdvanceMoved", "deadlineAfterLate", "deadlineAdvanceAfterLate",
    "deadlineWaiterAfterStop", "deadlineStopCount", "done"]
  pure 0

-- OWN4a: context cancellation parked and ready, fast and general paths, read-win late cancel.
private def runOWN4a : IO UInt32 := do
  let rec ← Rec.new [
    ("ownerTid", "none"), ("callerTid", "none"),
    ("fastResumeTid1", "none"), ("fastResumeTid2", "none"),
    ("fastParkedClass", "none"), ("fastParkedErrKind", "none"),
    ("fastParkedErrDetailLen", "0"), ("fastParkedCount", "0"),
    ("fastReadyClass", "none"), ("fastReadyErrKind", "none"),
    ("fastReadyErrDetailLen", "0"), ("fastReadyCount", "0"), ("fastReadyPend", "0"),
    ("fastAfterLate", "0"), ("fastExit", "none"),
    ("genResumeTid1", "none"), ("genResumeTid2", "none"),
    ("genPendArmed", "0"), ("genWaiterArmed", "0"), ("genPendAfterCancel", "0"),
    ("genWaiterAfterCancel", "0"), ("genStopTokenUnset", "0"), ("genAdvanceAfterCancel", "0"),
    ("genParkedClass", "none"), ("genParkedErrKind", "none"),
    ("genParkedErrDetailLen", "0"), ("genParkedCount", "0"),
    ("genPendAfter", "0"), ("genWaiterAfter", "0"), ("genAfterLate", "0"),
    ("genReadyClass", "none"), ("genReadyErrKind", "none"),
    ("genReadyErrDetailLen", "0"), ("genReadyCount", "0"), ("genReadyPend", "0"),
    ("genExit", "none"),
    ("rwResumeTid", "none"), ("rwClass", "none"), ("rwHex", ""), ("rwLen", "0"),
    ("rwSize", "0"), ("rwCount", "0"), ("rwTokenSet", "0"), ("rwCountAfterCancel", "0"),
    ("rwExit", "none"), ("done", "1")]
  let callerTid ← tidNow
  Rec.put rec "callerTid" (toString callerTid)
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN4a: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let slotRef ← IO.mkRef (0 : Nat)
  -- Episode 0: fast path parked cancel, second call ready cancel, late data inert.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r1 ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "fastResumeTid1" (toString t)
        recordOutcome rec "fastParked" r1
        let _ ← bump rec "fastParkedCount" 1
        pure ())
      let r2 ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "fastResumeTid2" (toString t)
        recordOutcome rec "fastReady" r2
        let _ ← bump rec "fastReadyCount" 1
        Rec.put rec "fastReadyPend" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "fastAfterLate" (← Rec.finding rec "fastParkedCount")
        pure ())
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          Rec.put rec "fastExit" (exitTag res)))
      LeanIn.Task.Async.ofIO (do
        let dummy ← LeanIn.Task.Join.new (α := Unit)
        LeanIn.Task.Task.cancel { cell := dummy, token := ctxTok } (Runtime.sharedPush e) ()
        checkWrite slot32 "own4a-late" "OWN4a fast late")
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 1: general path parked cancel, second call ready cancel, late data inert.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r1 ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "genResumeTid1" (toString t)
        recordOutcome rec "genParked" r1
        let _ ← bump rec "genParkedCount" 1
        pure ())
      let r2 ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "genResumeTid2" (toString t)
        recordOutcome rec "genReady" r2
        let _ ← bump rec "genReadyCount" 1
        Rec.put rec "genReadyPend" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "genAfterLate" (← Rec.finding rec "genParkedCount")
        pure ())
      pure (.ok ())
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          Rec.put rec "genExit" (exitTag res)))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "genPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "genWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        let dummy ← LeanIn.Task.Join.new (α := Unit)
        LeanIn.Task.Task.cancel { cell := dummy, token := ctxTok } (Runtime.sharedPush e) ()
        Rec.put rec "genPendAfterCancel" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "genWaiterAfterCancel" (toString (← LeanIn.Task.Join.waiterCount scell))
        Rec.put rec "genStopTokenUnset" (boolBit (!(← LeanIn.Task.Cancel.isSet stoken)))
        let moved ← Runtime.HarnessClock.advance hc
        Rec.put rec "genAdvanceAfterCancel" (boolBit moved)
        checkWrite slot32 "own4a-late" "OWN4a gen late")
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "genPendAfter" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "genWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount scell))
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 2: read wins, then late context cancel.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let resDone ← Event.new
    let gate ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "rw" r
        Rec.put rec "rwSize" "64"
        let _ ← bump rec "rwCount" 1
        Event.signal resDone
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
      pure (.ok r)
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          Rec.put rec "rwExit" (exitTag res)
          let t ← tidNow
          Rec.put rec "rwResumeTid" (toString t)))
      LeanIn.Task.Async.ofIO (checkWrite slot32 "own4a-win" "OWN4a rw win payload")
      let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
          Event.wait resDone
          let dummy ← LeanIn.Task.Join.new (α := Unit)
          LeanIn.Task.Task.cancel { cell := dummy, token := ctxTok } (Runtime.sharedPush e) ()
          Rec.put rec "rwTokenSet" (boolBit (← LeanIn.Task.Cancel.isSet ctxTok))
          Rec.put rec "rwCountAfterCancel" (← Rec.finding rec "rwCount")
          Event.signal gate
          pure ()) _root_.Task.Priority.dedicated)
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        awaitHelper helper "OWN4a rw"
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  emitRecord rec "OWN4a" [
    "ownerTid", "callerTid", "fastResumeTid1", "fastResumeTid2",
    "fastParkedClass", "fastParkedErrKind", "fastParkedErrDetailLen", "fastParkedCount",
    "fastReadyClass", "fastReadyErrKind", "fastReadyErrDetailLen", "fastReadyCount",
    "fastReadyPend", "fastAfterLate", "fastExit",
    "genResumeTid1", "genResumeTid2", "genPendArmed", "genWaiterArmed",
    "genPendAfterCancel", "genWaiterAfterCancel", "genStopTokenUnset",
    "genAdvanceAfterCancel", "genParkedClass", "genParkedErrKind",
    "genParkedErrDetailLen", "genParkedCount", "genPendAfter", "genWaiterAfter",
    "genAfterLate", "genReadyClass", "genReadyErrKind", "genReadyErrDetailLen",
    "genReadyCount", "genReadyPend", "genExit",
    "rwResumeTid", "rwClass", "rwHex", "rwLen", "rwSize", "rwCount",
    "rwTokenSet", "rwCountAfterCancel", "rwExit", "done"]
  pure 0

-- OWN4b: owner close parked and taken, post-close admitted ready call, explicit close, read-win close.
private def runOWN4b : IO UInt32 := do
  let rec ← Rec.new [
    ("ownerTid", "none"), ("callerTid", "none"),
    ("parkedResumeTid", "none"), ("parkedClass", "none"), ("parkedErrKind", "none"),
    ("parkedErrDetailLen", "0"), ("parkedCount", "0"), ("parkedPendAfter", "0"),
    ("parkedLateWrite", "0"), ("parkedExit", "none"),
    ("readyResumeTid", "none"), ("readyClass", "none"), ("readyErrKind", "none"),
    ("readyErrDetailLen", "0"), ("readyCount", "0"), ("readyPendArmed", "0"),
    ("readyWaiterArmed", "0"), ("readyExit", "none"),
    ("takePendArmed", "0"), ("takeWaiterArmed", "0"), ("takeResumeTid", "none"),
    ("takeClass", "none"), ("takeErrKind", "none"), ("takeErrDetailLen", "0"),
    ("takeCount", "0"), ("takePendAfterCancel", "0"), ("takeWaiterAfterCancel", "0"),
    ("takeStopTokenSet", "0"), ("takeCtxTokenSet", "0"), ("takePendAfter", "0"),
    ("takeWaiterAfter", "0"), ("takeAdvanceAfter", "0"), ("takeLateWrite", "0"),
    ("takeExit", "none"),
    ("explResumeTid", "none"), ("explClass", "none"), ("explErrKind", "none"),
    ("explErrDetailLen", "0"), ("explCount", "0"), ("explPendAfter", "0"), ("explExit", "none"),
    ("rwResumeTid", "none"), ("rwClass", "none"), ("rwHex", ""), ("rwLen", "0"),
    ("rwSize", "0"), ("rwCount", "0"), ("rwAfterClose", "0"), ("rwExit", "none"),
    ("done", "1")]
  let callerTid ← tidNow
  Rec.put rec "callerTid" (toString callerTid)
  let port ← peerStart
  if port == 0 then throw (IO.userError "OWN4b: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let slotRef ← IO.mkRef (0 : Nat)
  -- Episode 0: parked owner close on the fast path.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      pure (.ok r)
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          let t ← tidNow
          Rec.put rec "parkedResumeTid" (toString t)
          Rec.put rec "parkedExit" (exitTag res)
          match res with
          | .ok (.done r) =>
              recordOutcome rec "parked" r
              let _ ← bump rec "parkedCount" 1
              pure ()
          | _ => pure ()))
      LeanIn.Task.Async.ofIO (do
        Sched.Executor.stop e
        let ok ← peerWrite slot32 "own4b-late"
        Rec.put rec "parkedLateWrite" (boolBit (ok == 1))
        pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "parkedPendAfter" (toString (← Runtime.HarnessClock.pending hc))
        let _ ← peerClose slot32
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 1: admitted-lane post-close ready stop.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Sched.Executor.stop e)
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      pure (.ok r)
    let caller : LeanIn.Task.Async Unit := do
      LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ())
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          let t ← tidNow
          Rec.put rec "readyResumeTid" (toString t)
          Rec.put rec "readyExit" (exitTag res)
          match res with
          | .ok (.done r) =>
              recordOutcome rec "ready" r
              let _ ← bump rec "readyCount" 1
              pure ()
          | _ => pure ()))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "readyPendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "readyWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        let _ ← peerClose slot32
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 2: close publication takes the parked registration before stop/cancel settle.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      pure (.ok r)
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          let t ← tidNow
          Rec.put rec "takeResumeTid" (toString t)
          Rec.put rec "takeExit" (exitTag res)
          match res with
          | .ok (.done r) =>
              recordOutcome rec "take" r
              let _ ← bump rec "takeCount" 1
              pure ()
          | _ => pure ()))
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "takePendArmed" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "takeWaiterArmed" (toString (← LeanIn.Task.Join.waiterCount scell))
        Sched.Executor.stop e
        LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
        let dummy ← LeanIn.Task.Join.new (α := Unit)
        LeanIn.Task.Task.cancel { cell := dummy, token := ctxTok } (Runtime.sharedPush e) ()
        Rec.put rec "takePendAfterCancel" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "takeWaiterAfterCancel" (toString (← LeanIn.Task.Join.waiterCount scell))
        Rec.put rec "takeStopTokenSet" (boolBit (← LeanIn.Task.Cancel.isSet stoken))
        Rec.put rec "takeCtxTokenSet" (boolBit (← LeanIn.Task.Cancel.isSet ctxTok))
        let moved ← Runtime.HarnessClock.advance hc
        Rec.put rec "takeAdvanceAfter" (boolBit moved)
        let ok ← peerWrite slot32 "own4b-late"
        Rec.put rec "takeLateWrite" (boolBit (ok == 1))
        pure ())
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "takePendAfter" (toString (← Runtime.HarnessClock.pending hc))
        Rec.put rec "takeWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount scell))
        let _ ← peerClose slot32
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 3: explicit connection close then default controls.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.close pc
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      pure (.ok r)
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          let t ← tidNow
          Rec.put rec "explResumeTid" (toString t)
          Rec.put rec "explExit" (exitTag res)
          match res with
          | .ok (.done r) =>
              recordOutcome rec "expl" r
              let _ ← bump rec "explCount" 1
              pure ()
          | _ => pure ()))
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        Rec.put rec "explPendAfter" (toString (← Runtime.HarnessClock.pending hc))
        let _ ← peerClose slot32
        Sched.Executor.stop e
        pure ())
      pure ()
    Runtime.runFresh e caller
  -- Episode 4: read wins, then late owner close.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let slot32 ← nextSlot slotRef
    let ctxTok ← LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let resDone ← Event.new
    let gate ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error RecvOutcome) := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "ownerTid" (toString t)
        pure ())
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordOutcome rec "rw" r
        Rec.put rec "rwSize" "64"
        let _ ← bump rec "rwCount" 1
        Event.signal resDone
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait gate)
      pure (.ok r)
    let caller : LeanIn.Task.Async Unit := do
      let connCell ← (stepConnectReady e addr ctx body (fun res => do
          Rec.put rec "rwExit" (exitTag res)
          let t ← tidNow
          Rec.put rec "rwResumeTid" (toString t)))
      LeanIn.Task.Async.ofIO (checkWrite slot32 "own4b-rw" "OWN4b rw payload")
      let helper ← LeanIn.Task.Async.ofIO (IO.asTask (do
          Event.wait resDone
          Sched.Executor.stop e
          Rec.put rec "rwAfterClose" (← Rec.finding rec "rwCount")
          Event.signal gate
          pure ()) _root_.Task.Priority.dedicated)
      let _ ← awaitJoin connCell
      LeanIn.Task.Async.ofIO (do
        awaitHelper helper "OWN4b rw"
        let _ ← peerClose slot32
        pure ())
      pure ()
    Runtime.runFresh e caller
  emitRecord rec "OWN4b" [
    "ownerTid", "callerTid", "parkedResumeTid", "parkedClass", "parkedErrKind",
    "parkedErrDetailLen", "parkedCount", "parkedPendAfter", "parkedLateWrite", "parkedExit",
    "readyResumeTid", "readyClass", "readyErrKind", "readyErrDetailLen", "readyCount",
    "readyPendArmed", "readyWaiterArmed", "readyExit",
    "takePendArmed", "takeWaiterArmed", "takeResumeTid", "takeClass", "takeErrKind",
    "takeErrDetailLen", "takeCount", "takePendAfterCancel", "takeWaiterAfterCancel",
    "takeStopTokenSet", "takeCtxTokenSet", "takePendAfter", "takeWaiterAfter",
    "takeAdvanceAfter", "takeLateWrite", "takeExit",
    "explResumeTid", "explClass", "explErrKind", "explErrDetailLen", "explCount",
    "explPendAfter", "explExit",
    "rwResumeTid", "rwClass", "rwHex", "rwLen", "rwSize", "rwCount", "rwAfterClose",
    "rwExit", "done"]
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN2a"] => runOWN2a
  | ["OWN2b"] => runOWN2b
  | ["OWN2c"] => runOWN2c
  | ["OWN3a"] => runOWN3a
  | ["OWN3b"] => runOWN3b
  | ["OWN3c"] => runOWN3c
  | ["OWN4a"] => runOWN4a
  | ["OWN4b"] => runOWN4b
  | _ =>
      IO.eprintln "usage: OWN2a|OWN2b|OWN2c|OWN3a|OWN3b|OWN3c|OWN4a|OWN4b"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
