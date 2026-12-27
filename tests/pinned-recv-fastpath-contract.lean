module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Net.Error

open LeanIn

namespace PinnedRecvFastpathContract

@[extern "ol_peer_start"] opaque peerStart : IO UInt32
@[extern "ol_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "ol_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "ol_peer_shutdown"] opaque peerShutdown (slot : UInt32) : IO UInt32
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private abbrev Exec := Sched.Executor LeanIn.Task.Item 256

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

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def boolBit (b : Bool) : String := if b then "1" else "0"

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

private def bump (r : Rec) (k : String) (n : Nat) : IO Nat := do
  let cur ← r.m.atomically do
    match (← get).find? (fun kv => kv.1 == k) with
    | some (_, v) => pure (v.toNat!)
    | none        => pure 0
  let next := cur + n
  Rec.put r k (toString next)
  pure next

private def emitRecord (rec : Rec) (caseId : String) (keys : List String) : IO Unit := do
  let mut line := s!"record:pinnedRecvFastpath|case={caseId}"
  for k in keys do
    let v ← Rec.finding rec k
    line := line ++ "|" ++ k ++ "=" ++ v
  IO.println line
  (← IO.getStdout).flush

private abbrev RecvShape := Option (Option ByteArray)
private abbrev NetRecvShape := Except LeanIn.Net.Error RecvShape

private def mkCtx (e : Exec) (tok : LeanIn.Task.Cancel) : LeanIn.Task.Ctx :=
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

private def awaitEAsync {ε α : Type} (a : LeanIn.Task.EAsync ε α) :
    LeanIn.Task.EAsync IO.Error (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private def pushFence (e : Exec) (ev : Event) : IO Unit := do
  match ← Sched.Executor.tryPushPinnedRaw e 0 (LeanIn.Task.Item.ofAction (Event.signal ev)) with
  | .accepted => pure ()
  | .refused => throw (IO.userError "fence push refused")

private def currentExec (cell : Std.Mutex (Option Exec)) : IO Exec := do
  let some e ← cell.atomically do pure (← get)
    | throw (IO.userError "episode executor was not published")
  pure e

private def runPinnedEpisode {α : Type} (curE : Std.Mutex (Option Exec))
    (addr : Std.Net.SocketAddress) (tok : LeanIn.Task.Cancel)
    (body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error α)) : IO α := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  curE.atomically do set (some e)
  let outcomeCell ← Std.Mutex.new (none : Option (Except IO.Error α))
  let caller : LeanIn.Task.Async Unit := do
    let ctx := mkCtx e tok
    let cell ← LeanIn.Task.Join.new (α := Except Runtime.Io.ConnectFailure
      (Runtime.PinnedBodyExit α))
    (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun res _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
        pure ()) ctx
    let res ← awaitJoin cell
    LeanIn.Task.Async.ofIO do
      outcomeCell.atomically do
        match res with
        | .ok (.done v) => set (some (Except.ok v : Except IO.Error α))
        | .ok (.lost err) => set (some (Except.error err : Except IO.Error α))
        | .error _ => set (some (Except.error (IO.userError "episode connect refused") : Except IO.Error α))
    LeanIn.Task.Async.ofIO (Sched.Executor.stop e)
    pure ()
  Runtime.runFresh e caller
  let outcomeOpt ← outcomeCell.atomically do pure (← get)
  match outcomeOpt with
  | some (.ok v) => pure v
  | some (.error err) => throw (IO.userError s!"episode body failed: {errorText err}")
  | none => throw (IO.userError "episode produced no result")

-- Measurement arm: one closed connection, N no-controls recvWithPinned fallbacks, one fresh process.
private partial def fallbackLoop (pc : Runtime.PinnedConn) (clock : Runtime.Clock) :
    Nat → Nat → Runtime.Pinned (Except String Nat)
  | 0, errs => pure (.ok errs)
  | k + 1, errs => do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock
        { size := 8, deadline := none, stop := none }
      match r with
      | .error _ => fallbackLoop pc clock k (errs + 1)
      | .ok _ => pure (.error "pinnedRecvFastpathMeasure: closed-connection receive succeeded")

private def runMeasure (n : Nat) : IO UInt32 := do
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedRecvFastpathMeasure: peer listener did not bind")
  -- Known IO.mkRef control in both N=0 and N=1 processes; the pinned lean_st_mk_ref detector
  -- must observe it before any absence field is read.
  let controlRef ← IO.mkRef (0 : Nat)
  let _ ← controlRef.get
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let addr := Runtime.loopback port.toUInt16
  let resultCell ← Std.Mutex.new (none : Option (Except String Nat))
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Nat) := fun pc => do
    let _ ← Runtime.PinnedConn.close pc
    let r ← fallbackLoop pc clock n 0
    match r with
    | .ok got => pure (.ok got)
    | .error msg => throw (IO.userError msg)
  let caller : LeanIn.Task.Async Unit := do
    let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let cell ← LeanIn.Task.Join.new (α := Except Runtime.Io.ConnectFailure
      (Runtime.PinnedBodyExit Nat))
    (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun res _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
        pure ()) ctx
    let res ← awaitJoin cell
    LeanIn.Task.Async.ofIO do
      resultCell.atomically do
        match res with
        | .ok (.done got) => set (some (Except.ok got : Except String Nat))
        | .ok (.lost err) => set (some (Except.error (errorText err) : Except String Nat))
        | .error _ => set (some (Except.error "closed-connection connect refused" : Except String Nat))
    LeanIn.Task.Async.ofIO (Sched.Executor.stop e)
    pure ()
  Runtime.runFresh e caller
  let _ ← peerClose 0
  let resultOpt ← resultCell.atomically do pure (← get)
  let errs ← match resultOpt with
    | some (.ok got) => pure got
    | some (.error msg) => throw (IO.userError msg)
    | none => throw (IO.userError "pinnedRecvFastpathMeasure: no receive result recorded")
  if errs != n then
    throw (IO.userError s!"pinnedRecvFastpathMeasure: {errs} errors, expected {n}")
  IO.println s!"pinnedRecvFastpathMeasure|n={n}|fallbacks={n}|errors={errs}|done=1"
  (← IO.getStdout).flush
  pure 0

-- Live open-route measurement: one owner-lane root spawns child A then child B in owner-FIFO order.
-- Child A either returns without receive (N=0) or arms one default recvWithPinned on the empty socket
-- (N=1); child B writes the 8-byte payload only after child A has armed/suspended. No close or extra gate is
-- used; the N=1 - N=0 delta isolates one live open-route no-controls fallback receive.
private def runLiveMeasure (n : Nat) : IO UInt32 := do
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedRecvFastpathMeasure: live peer listener did not bind")
  let controlRef ← IO.mkRef (0 : Nat)
  let _ ← controlRef.get
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let addr := Runtime.loopback port.toUInt16
  let resultCell ← Std.Mutex.new (none : Option (Except String Nat))
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Nat) := fun pc => do
    let childA : Runtime.Pinned Nat := do
      if n == 0 then
        pure 0
      else
        let r ← Runtime.PinnedConn.recvWithPinned pc clock
          { size := 8, deadline := none, stop := none }
        match r with
        | .ok (some (some b)) =>
            if b.size == 8 && hexBytes b == "6c6976652d6f6b21" then pure 1
            else throw (IO.userError "pinnedRecvFastpathMeasure: live receive returned unexpected bytes")
        | .ok (some none) => throw (IO.userError "pinnedRecvFastpathMeasure: live receive returned eof")
        | .ok none => throw (IO.userError "pinnedRecvFastpathMeasure: live receive returned none")
        | .error _ => throw (IO.userError "pinnedRecvFastpathMeasure: live receive returned error")
    let childB : Runtime.Pinned Unit := do
      let w ← Runtime.PinnedConn.liftIO (α := UInt32) (peerWrite 0 "live-ok!")
      if w != 1 then
        throw (IO.userError "pinnedRecvFastpathMeasure: live peer write failed")
      pure ()
    let ta ← Runtime.Pinned.spawn childA
    let tb ← Runtime.Pinned.spawn childB
    let got ← Runtime.Pinned.await ta
    let _ ← Runtime.Pinned.await tb
    pure (.ok got)
  let caller : LeanIn.Task.Async Unit := do
    let ctxTok ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let ctx := mkCtx e ctxTok
    let cell ← LeanIn.Task.Join.new (α := Except Runtime.Io.ConnectFailure
      (Runtime.PinnedBodyExit Nat))
    (Runtime.connectPinned e addr (5000 : UInt32) body).step
      (fun res _ => do
        let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) res
        pure ()) ctx
    let res ← awaitJoin cell
    LeanIn.Task.Async.ofIO do
      resultCell.atomically do
        match res with
        | .ok (.done got) => set (some (Except.ok got : Except String Nat))
        | .ok (.lost err) => set (some (Except.error (errorText err) : Except String Nat))
        | .error _ => set (some (Except.error "live-measure connect refused" : Except String Nat))
    LeanIn.Task.Async.ofIO (Sched.Executor.stop e)
    pure ()
  Runtime.runFresh e caller
  let _ ← peerClose 0
  let resultOpt ← resultCell.atomically do pure (← get)
  let got ← match resultOpt with
    | some (.ok got) => pure got
    | some (.error msg) => throw (IO.userError msg)
    | none => throw (IO.userError "pinnedRecvFastpathMeasure: no live result recorded")
  if got != n then
    throw (IO.userError s!"pinnedRecvFastpathMeasure: live receives {got}, expected {n}")
  IO.println s!"pinnedRecvFastpathMeasure|mode=live|n={n}|receives={got}|errors=0|done=1"
  (← IO.getStdout).flush
  pure 0

-- Shared behavior record helpers.
private def putShapeFull (rec : Rec) (pfx : String) (size : Nat) (r : NetRecvShape) : IO Unit := do
  let (cls, hex, len) :=
    match r with
    | .ok (some (some b)) => ("data", hexBytes b, b.size)
    | .ok (some none)     => ("eof", "", 0)
    | .ok none            => ("none", "", 0)
    | .error _            => ("error", "", 0)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "Hex") hex
  Rec.put rec (pfx ++ "Len") (toString len)
  Rec.put rec (pfx ++ "Size") (toString size)
  let _ ← bump rec (pfx ++ "Count") 1

private def putBytesOnly (rec : Rec) (pfx : String) (r : NetRecvShape) : IO Unit := do
  let (hex, len) :=
    match r with
    | .ok (some (some b)) => (hexBytes b, b.size)
    | _                   => ("", 0)
  Rec.put rec (pfx ++ "Hex") hex
  Rec.put rec (pfx ++ "Len") (toString len)
  let _ ← bump rec (pfx ++ "Count") 1

private def putOutcomeErr (rec : Rec) (pfx : String) (r : NetRecvShape) : IO Unit := do
  let (cls, kind) :=
    match r with
    | .ok (some (some _)) => ("data", "none")
    | .ok (some none)     => ("eof", "none")
    | .ok none            => ("none", "none")
    | .error e            => ("error", netTag e)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "ErrKind") kind
  let _ ← bump rec (pfx ++ "Count") 1

private def putClassHexLen (rec : Rec) (pfx : String) (r : NetRecvShape) : IO Unit := do
  let (cls, hex, len) :=
    match r with
    | .ok (some (some b)) => ("data", hexBytes b, b.size)
    | .ok (some none)     => ("eof", "", 0)
    | .ok none            => ("none", "", 0)
    | .error _            => ("error", "", 0)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "Hex") hex
  Rec.put rec (pfx ++ "Len") (toString len)
  let _ ← bump rec (pfx ++ "Count") 1

private def parseNatArg (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinnedRecvFastpath: invalid count argument: {s}")

private def parseBitArg (s : String) : IO Nat := do
  let n ← parseNatArg s
  if n != 0 && n != 1 then
    throw (IO.userError s!"pinnedRecvFastpath: invalid bit argument: {s}")
  pure n

private def recvDefault (pc : Runtime.PinnedConn) (clock : Runtime.Clock) (size : UInt64) :
    Runtime.Pinned NetRecvShape :=
  Runtime.PinnedConn.recvWithPinned pc clock { size := size, deadline := none, stop := none }

private def runRouteWith (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) :
    Runtime.Pinned (Except IO.Error (Except LeanIn.Net.Error RecvShape)) :=
  Runtime.Pinned.handle
    ((Runtime.PinnedConn.route pc).run
      (fun pc' => awaitEAsync (Runtime.PinnedConn.recvWith? pc' clock controls)))
    (fun e => pure (.error e))

private def fp2Keys : List String := [
  "ownerTid", "dataClass", "dataHex", "dataLen", "dataSize", "dataCount", "dataTid",
  "lateHex", "lateLen", "lateCount", "lateTid",
  "splitFirstHex", "splitFirstLen", "splitRestHex", "splitRestLen",
  "splitFirstCount", "splitRestCount",
  "cancelClass", "cancelErrKind", "cancelCount", "cancelAfterLate", "cancelTid",
  "readyCancelClass", "readyCancelErrKind", "readyCancelCount",
  "readyCancelPreservedHex", "readyCancelPreservedLen",
  "closeClass", "closeErrKind", "closeCount", "closeAfterLate", "closeTid",
  "firstWinClass", "firstWinHex", "firstWinLen", "firstWinCount", "firstWinAfterClose",
  "withqClass", "withqHex", "withqLen", "withqCount", "withqTid",
  "allocAtomicNewDelta", "allocRefNewDelta", "allocCellDelta", "allocReduced", "done"]

private def fp2Defaults : List (String × String) := [
  ("ownerTid", "0"), ("dataClass", "error"), ("dataHex", ""), ("dataLen", "0"),
  ("dataSize", "0"), ("dataCount", "0"), ("dataTid", "0"),
  ("lateHex", ""), ("lateLen", "0"), ("lateCount", "0"), ("lateTid", "0"),
  ("splitFirstHex", ""), ("splitFirstLen", "0"), ("splitRestHex", ""), ("splitRestLen", "0"),
  ("splitFirstCount", "0"), ("splitRestCount", "0"),
  ("cancelClass", "none"), ("cancelErrKind", "none"), ("cancelCount", "0"),
  ("cancelAfterLate", "0"), ("cancelTid", "0"),
  ("readyCancelClass", "none"), ("readyCancelErrKind", "none"), ("readyCancelCount", "0"),
  ("readyCancelPreservedHex", ""), ("readyCancelPreservedLen", "0"),
  ("closeClass", "none"), ("closeErrKind", "none"), ("closeCount", "0"),
  ("closeAfterLate", "0"), ("closeTid", "0"),
  ("firstWinClass", "none"), ("firstWinHex", ""), ("firstWinLen", "0"), ("firstWinCount", "0"),
  ("firstWinAfterClose", "0"),
  ("withqClass", "none"), ("withqHex", ""), ("withqLen", "0"), ("withqCount", "0"),
  ("withqTid", "0"), ("allocReduced", "0")]

private def runFP2 (allocAtomic allocRef allocCell allocReduced : Nat) : IO UInt32 := do
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedRecvFastpath FP2: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let rec ← Rec.new fp2Defaults
  Rec.put rec "allocAtomicNewDelta" (toString allocAtomic)
  Rec.put rec "allocRefNewDelta" (toString allocRef)
  Rec.put rec "allocCellDelta" (toString allocCell)
  Rec.put rec "allocReduced" (toString allocReduced)
  Rec.put rec "done" "1"
  let curE ← Std.Mutex.new (none : Option Exec)
  let hc1 ← Runtime.HarnessClock.new
  let hc2 ← Runtime.HarnessClock.new
  let hc3 ← Runtime.HarnessClock.new
  let hc4 ← Runtime.HarnessClock.new
  let hc5 ← Runtime.HarnessClock.new
  let hc6 ← Runtime.HarnessClock.new
  let hc7 ← Runtime.HarnessClock.new
  let c1 := Runtime.HarnessClock.clock hc1
  let c2 := Runtime.HarnessClock.clock hc2
  let c3 := Runtime.HarnessClock.clock hc3
  let c4 := Runtime.HarnessClock.clock hc4
  let c5 := Runtime.HarnessClock.clock hc5
  let c6 := Runtime.HarnessClock.clock hc6
  let c7 := Runtime.HarnessClock.clock hc7

  let s1 ← Event.new; let d1 ← Event.new; let ep1 ← Event.new
  let s2 ← Event.new; let ep2 ← Event.new
  let s3 ← Event.new; let fence3 ← Event.new
  let cancel3Done ← Event.new; let afterLate3 ← Event.new; let ep3 ← Event.new
  let s4 ← Event.new; let readyGate4 ← Event.new; let ep4 ← Event.new
  let s5 ← Event.new; let fence5 ← Event.new
  let close5Done ← Event.new; let afterLate5 ← Event.new; let ep5 ← Event.new
  let s6 ← Event.new; let data6Done ← Event.new; let afterClose6 ← Event.new; let ep6 ← Event.new
  let s7 ← Event.new; let ep7 ← Event.new

  let tok1 ← LeanIn.Task.Cancel.new
  let tok2 ← LeanIn.Task.Cancel.new
  let tok3 ← LeanIn.Task.Cancel.new
  let cell3 ← LeanIn.Task.Join.new (α := Unit)
  let handle3 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cell3 tok3
  let tok4 ← LeanIn.Task.Cancel.new
  let cell4 ← LeanIn.Task.Join.new (α := Unit)
  let handle4 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cell4 tok4
  let tok5 ← LeanIn.Task.Cancel.new
  let tok6 ← LeanIn.Task.Cancel.new
  let tok7 ← LeanIn.Task.Cancel.new

  let background : IO Unit := do
    Rec.put rec "ownerTid" (toString (← tidNow))
    -- Episode 1: short data with late data.
    runPinnedEpisode curE addr tok1 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s1
        pure ())
      let r1 ← recvDefault pc c1 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putShapeFull rec "data" 64 r1
        Rec.put rec "dataTid" (toString (← tidNow))
        Event.signal d1
        pure ())
      let r2 ← recvDefault pc c1 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putBytesOnly rec "late" r2
        Rec.put rec "lateTid" (toString (← tidNow))
        Event.signal ep1
        pure ())
      pure (.ok ()))
    -- Episode 2: no-loss remainder.
    runPinnedEpisode curE addr tok2 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s2
        pure ())
      let r1 ← recvDefault pc c2 8
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putBytesOnly rec "splitFirst" r1
        pure ())
      let r2 ← recvDefault pc c2 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putBytesOnly rec "splitRest" r2
        Event.signal ep2
        pure ())
      pure (.ok ()))
    -- Episode 3: parked caller ctx.cancel token cancelled by Task.Task.cancel.
    runPinnedEpisode curE addr tok3 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s3
        pure ())
      let r ← recvDefault pc c3 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putOutcomeErr rec "cancel" r
        Rec.put rec "cancelTid" (toString (← tidNow))
        Event.signal cancel3Done
        Event.wait afterLate3
        Event.signal ep3
        pure ())
      pure (.ok ()))
    -- Episode 4: ready-cancelled token does not consume peer bytes.
    runPinnedEpisode curE addr tok4 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s4
        Event.wait readyGate4
        pure ())
      let r1 ← recvDefault pc c4 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putOutcomeErr rec "readyCancel" r1
        pure ())
      let r2 ← Runtime.PinnedConn.recvOnDeliverRoute pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let (hex, len) :=
          match r2 with
          | some b => (hexBytes b, b.size)
          | none => ("", 0)
        Rec.put rec "readyCancelPreservedHex" hex
        Rec.put rec "readyCancelPreservedLen" (toString len)
        Event.signal ep4
        pure ())
      pure (.ok ()))
    -- Episode 5: owner close settles parked receive .closed; late data inert.
    let closeOutcome ← runPinnedEpisode curE addr tok5 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s5
        pure ())
      let r ← recvDefault pc c5 64
      pure (.ok r))
    putOutcomeErr rec "close" closeOutcome
    Rec.put rec "closeTid" (toString (← tidNow))
    Event.signal close5Done
    Event.wait afterLate5
    Event.signal ep5
    -- Episode 6: read wins before owner stop; no second closed result.
    runPinnedEpisode curE addr tok6 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s6
        pure ())
      let r ← recvDefault pc c6 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putClassHexLen rec "firstWin" r
        Event.signal data6Done
        Event.wait afterClose6
        Event.signal ep6
        pure ())
      pure (.ok ()))
    -- Episode 7: recvWith? owner-lane control through PinnedConn.route.run.
    runPinnedEpisode curE addr tok7 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s7
        pure ())
      let r ← runRouteWith pc c7 { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let putClass := fun (cls hex len : String) => do
          Rec.put rec "withqClass" cls
          Rec.put rec "withqHex" hex
          Rec.put rec "withqLen" len
          let _ ← bump rec "withqCount" 1
          pure ()
        match r with
        | .ok (.ok shape) =>
            match shape with
            | some (some b) => putClass "data" (hexBytes b) (toString b.size)
            | some none => putClass "eof" "" "0"
            | none => putClass "none" "" "0"
        | .ok (.error _) | .error _ => putClass "error" "" "0"
        Rec.put rec "withqTid" (toString (← tidNow))
        Event.signal ep7
        pure ())
      pure (.ok ()))

  let task ← IO.asTask background _root_.Task.Priority.dedicated

  -- Episode 1
  Event.wait s1
  let w ← peerWrite 0 "FP2-9byte"
  if w != 1 then throw (IO.userError "FP2: peer write 0 failed")
  Event.wait d1
  let w ← peerWrite 0 "late!"
  if w != 1 then throw (IO.userError "FP2: peer write late failed")
  Event.wait ep1
  let _ ← peerClose 0

  -- Episode 2
  Event.wait s2
  let w ← peerWrite 1 "0123456789abcdefghij"
  if w != 1 then throw (IO.userError "FP2: peer write split failed")
  Event.wait ep2
  let _ ← peerClose 1

  -- Episode 3
  Event.wait s3
  let e3 ← currentExec curE
  pushFence e3 fence3
  Event.wait fence3
  LeanIn.Task.Task.cancel handle3 (Runtime.sharedPush e3) ()
  Event.wait cancel3Done
  let w ← peerWrite 2 "late!"
  if w != 1 then throw (IO.userError "FP2: peer write late cancel failed")
  let cancelCount ← Rec.finding rec "cancelCount"
  Rec.put rec "cancelAfterLate" cancelCount
  Event.signal afterLate3
  Event.wait ep3
  let _ ← peerClose 2

  -- Episode 4
  Event.wait s4
  let w ← peerWrite 3 "FP2-keep"
  if w != 1 then throw (IO.userError "FP2: peer write ready cancel failed")
  let e4 ← currentExec curE
  LeanIn.Task.Task.cancel handle4 (Runtime.sharedPush e4) ()
  Event.signal readyGate4
  Event.wait ep4
  let _ ← peerClose 3

  -- Episode 5
  Event.wait s5
  let e5 ← currentExec curE
  pushFence e5 fence5
  Event.wait fence5
  Sched.Executor.stop e5
  Event.wait close5Done
  let w ← peerWrite 4 "late!"
  if w != 1 then throw (IO.userError "FP2: peer write late close failed")
  let closeCount ← Rec.finding rec "closeCount"
  Rec.put rec "closeAfterLate" closeCount
  Event.signal afterLate5
  Event.wait ep5
  let _ ← peerClose 4

  -- Episode 6
  Event.wait s6
  let w ← peerWrite 5 "first-win"
  if w != 1 then throw (IO.userError "FP2: peer write first-win failed")
  Event.wait data6Done
  let e6 ← currentExec curE
  Sched.Executor.stop e6
  let firstWinCount ← Rec.finding rec "firstWinCount"
  Rec.put rec "firstWinAfterClose" firstWinCount
  Event.signal afterClose6
  Event.wait ep6
  let _ ← peerClose 5

  -- Episode 7
  Event.wait s7
  let w ← peerWrite 6 "withq-ok"
  if w != 1 then throw (IO.userError "FP2: peer write withq failed")
  Event.wait ep7
  let _ ← peerClose 6

  match ← IO.wait task with
  | .ok () => pure ()
  | .error err => throw (IO.userError s!"FP2: background episodes failed: {errorText err}")
  emitRecord rec "FP2" fp2Keys
  pure 0

private def fp3Keys : List String := [
  "ownerTid", "bareCancelTokenSet", "bareCancelResumeBeforeData",
  "bareCancelClass", "bareCancelDataHex", "bareCancelDataLen",
  "bareCancelCount", "bareCancelTid",
  "taskCancelClass", "taskCancelErrKind", "taskCancelCount", "taskCancelAfterLate",
  "taskCancelTid", "leafWatchDelta", "leafUnwatchDelta", "cancelWatchDelta",
  "closedBasemutexLockDelta", "allocAtomicNewDelta", "allocRefNewDelta",
  "allocCellDelta", "allocReduced", "done"]

private def fp3Defaults : List (String × String) := [
  ("ownerTid", "0"), ("bareCancelTokenSet", "0"), ("bareCancelResumeBeforeData", "0"),
  ("bareCancelClass", "none"), ("bareCancelDataHex", ""), ("bareCancelDataLen", "0"),
  ("bareCancelCount", "0"), ("bareCancelTid", "0"),
  ("taskCancelClass", "none"), ("taskCancelErrKind", "none"), ("taskCancelCount", "0"),
  ("taskCancelAfterLate", "0"), ("taskCancelTid", "0"), ("allocReduced", "0")]

private def runFP3 (leafWatch leafUnwatch cancelWatch lockDelta allocAtomic allocRef allocCell
    allocReduced : Nat) : IO UInt32 := do
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedRecvFastpath FP3: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let rec ← Rec.new fp3Defaults
  Rec.put rec "leafWatchDelta" (toString leafWatch)
  Rec.put rec "leafUnwatchDelta" (toString leafUnwatch)
  Rec.put rec "cancelWatchDelta" (toString cancelWatch)
  Rec.put rec "closedBasemutexLockDelta" (toString lockDelta)
  Rec.put rec "allocAtomicNewDelta" (toString allocAtomic)
  Rec.put rec "allocRefNewDelta" (toString allocRef)
  Rec.put rec "allocCellDelta" (toString allocCell)
  Rec.put rec "allocReduced" (toString allocReduced)
  Rec.put rec "done" "1"

  let curE ← Std.Mutex.new (none : Option Exec)
  let hc1 ← Runtime.HarnessClock.new
  let hc2 ← Runtime.HarnessClock.new
  let c1 := Runtime.HarnessClock.clock hc1
  let c2 := Runtime.HarnessClock.clock hc2
  let tok1 ← LeanIn.Task.Cancel.new
  let tok2 ← LeanIn.Task.Cancel.new
  let cell2 ← LeanIn.Task.Join.new (α := Unit)
  let handle2 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cell2 tok2
  let s1 ← Event.new; let fence1 ← Event.new; let fence1b ← Event.new
  let bareDataDone ← Event.new; let afterDataGate ← Event.new; let ep1 ← Event.new
  let s2 ← Event.new; let fence2 ← Event.new
  let taskCancelDone ← Event.new; let afterLate2 ← Event.new; let ep2 ← Event.new

  let background : IO Unit := do
    Rec.put rec "ownerTid" (toString (← tidNow))
    runPinnedEpisode curE addr tok1 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s1
        pure ())
      let r ← recvDefault pc c1 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let (cls, hex, len) :=
          match r with
          | .ok (some (some b)) => ("data", hexBytes b, b.size)
          | .ok (some none) => ("eof", "", 0)
          | .ok none => ("none", "", 0)
          | .error _ => ("error", "", 0)
        Rec.put rec "bareCancelClass" cls
        Rec.put rec "bareCancelDataHex" hex
        Rec.put rec "bareCancelDataLen" (toString len)
        let _ ← bump rec "bareCancelCount" 1
        Rec.put rec "bareCancelTid" (toString (← tidNow))
        Event.signal bareDataDone
        Event.wait afterDataGate
        Event.signal ep1
        pure ())
      pure (.ok ()))
    runPinnedEpisode curE addr tok2 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s2
        pure ())
      let r ← recvDefault pc c2 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putOutcomeErr rec "taskCancel" r
        Rec.put rec "taskCancelTid" (toString (← tidNow))
        Event.signal taskCancelDone
        Event.wait afterLate2
        Event.signal ep2
        pure ())
      pure (.ok ()))

  let task ← IO.asTask background _root_.Task.Priority.dedicated

  -- Episode 1: bare Cancel.cancel must leave the parked Leaf-registered receive parked.
  Event.wait s1
  let e1 ← currentExec curE
  pushFence e1 fence1
  Event.wait fence1
  LeanIn.Task.Cancel.cancel tok1
  Rec.put rec "bareCancelTokenSet" (boolBit (← LeanIn.Task.Cancel.isSet tok1))
  pushFence e1 fence1b
  Event.wait fence1b
  let before ← Rec.finding rec "bareCancelCount"
  Rec.put rec "bareCancelResumeBeforeData" before
  let w ← peerWrite 0 "FP3-bare!"
  if w != 1 then throw (IO.userError "FP3: peer write bare failed")
  Event.wait bareDataDone
  Event.signal afterDataGate
  Event.wait ep1
  let _ ← peerClose 0

  -- Episode 2: Task.Task.cancel settles parked receive .cancelled, late data inert.
  Event.wait s2
  let e2 ← currentExec curE
  pushFence e2 fence2
  Event.wait fence2
  LeanIn.Task.Task.cancel handle2 (Runtime.sharedPush e2) ()
  Event.wait taskCancelDone
  let w ← peerWrite 1 "late!"
  if w != 1 then throw (IO.userError "FP3: peer write late task cancel failed")
  let after ← Rec.finding rec "taskCancelCount"
  Rec.put rec "taskCancelAfterLate" after
  Event.signal afterLate2
  Event.wait ep2
  let _ ← peerClose 1

  match ← IO.wait task with
  | .ok () => pure ()
  | .error err => throw (IO.userError s!"FP3: background episodes failed: {errorText err}")
  emitRecord rec "FP3" fp3Keys
  pure 0

private def fp6Keys : List String := [
  "ownerTid",
  "liveFallbackCount", "closedFallbackCount",
  "baseLiveLockDelta", "headLiveLockDelta",
  "headLiveLeafWatchDelta", "headLiveLeafUnwatchDelta", "headLiveCancelWatchDelta",
  "headLiveMutexNewDelta",
  "baseLiveOwnerWaitRegisterDelta", "headLiveOwnerWaitRegisterDelta",
  "baseLiveOwnerWaitCommitDelta", "headLiveOwnerWaitCommitDelta",
  "baseLiveOwnerWaitSealTotal", "headLiveOwnerWaitSealTotal",
  "baseClosedLockDelta", "headClosedLockDelta",
  "headClosedLeafWatchDelta", "headClosedLeafUnwatchDelta", "headClosedCancelWatchDelta",
  "headClosedMutexNewDelta",
  "baseClosedOwnerWaitRegisterDelta", "headClosedOwnerWaitRegisterDelta",
  "baseClosedOwnerWaitCommitDelta", "headClosedOwnerWaitCommitDelta",
  "liveClass", "liveHex", "liveLen", "liveCount", "liveTid",
  "lateHex", "lateLen", "lateCount", "lateTid",
  "splitFirstHex", "splitFirstLen", "splitRestHex", "splitRestLen",
  "splitFirstCount", "splitRestCount",
  "cancelClass", "cancelErrKind", "cancelCount", "cancelAfterLate", "cancelTid",
  "closeClass", "closeErrKind", "closeCount", "closeAfterLate", "closeTid",
  "firstWinClass", "firstWinHex", "firstWinLen", "firstWinCount", "firstWinAfterClose",
  "withqClass", "withqHex", "withqLen", "withqCount", "withqTid",
  "postStopClass", "postStopErrKind", "postStopCount", "postStopStopping", "postStopTid",
  "done"]

private def fp6Defaults : List (String × String) := [
  ("ownerTid", "0"), ("liveFallbackCount", "0"), ("closedFallbackCount", "0"),
  ("baseLiveLockDelta", "0"), ("headLiveLockDelta", "0"),
  ("headLiveLeafWatchDelta", "0"), ("headLiveLeafUnwatchDelta", "0"),
  ("headLiveCancelWatchDelta", "0"), ("headLiveMutexNewDelta", "0"),
  ("baseLiveOwnerWaitRegisterDelta", "0"), ("headLiveOwnerWaitRegisterDelta", "0"),
  ("baseLiveOwnerWaitCommitDelta", "0"), ("headLiveOwnerWaitCommitDelta", "0"),
  ("baseLiveOwnerWaitSealTotal", "0"), ("headLiveOwnerWaitSealTotal", "0"),
  ("baseClosedLockDelta", "0"), ("headClosedLockDelta", "0"),
  ("headClosedLeafWatchDelta", "0"), ("headClosedLeafUnwatchDelta", "0"),
  ("headClosedCancelWatchDelta", "0"), ("headClosedMutexNewDelta", "0"),
  ("baseClosedOwnerWaitRegisterDelta", "0"), ("headClosedOwnerWaitRegisterDelta", "0"),
  ("baseClosedOwnerWaitCommitDelta", "0"), ("headClosedOwnerWaitCommitDelta", "0"),
  ("liveClass", "none"), ("liveHex", ""), ("liveLen", "0"), ("liveCount", "0"), ("liveTid", "0"),
  ("lateHex", ""), ("lateLen", "0"), ("lateCount", "0"), ("lateTid", "0"),
  ("splitFirstHex", ""), ("splitFirstLen", "0"), ("splitRestHex", ""), ("splitRestLen", "0"),
  ("splitFirstCount", "0"), ("splitRestCount", "0"),
  ("cancelClass", "none"), ("cancelErrKind", "none"), ("cancelCount", "0"),
  ("cancelAfterLate", "0"), ("cancelTid", "0"),
  ("closeClass", "none"), ("closeErrKind", "none"), ("closeCount", "0"),
  ("closeAfterLate", "0"), ("closeTid", "0"),
  ("firstWinClass", "none"), ("firstWinHex", ""), ("firstWinLen", "0"), ("firstWinCount", "0"),
  ("firstWinAfterClose", "0"),
  ("withqClass", "none"), ("withqHex", ""), ("withqLen", "0"), ("withqCount", "0"), ("withqTid", "0"),
  ("postStopClass", "none"), ("postStopErrKind", "none"), ("postStopCount", "0"),
  ("postStopStopping", "0"), ("postStopTid", "0"), ("done", "1")]

private def runFP6
    (liveFallback closedFallback baseLiveLock headLiveLock
     headLiveLeafWatch headLiveLeafUnwatch headLiveCancelWatch headLiveMutexNew
     baseLiveOWRegister headLiveOWRegister baseLiveOWCommit headLiveOWCommit
     baseLiveOWSeal headLiveOWSeal
     baseClosedLock headClosedLock headClosedLeafWatch headClosedLeafUnwatch
     headClosedCancelWatch headClosedMutexNew
     baseClosedOWRegister headClosedOWRegister baseClosedOWCommit headClosedOWCommit : Nat) :
    IO UInt32 := do
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "pinnedRecvFastpath FP6: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let rec ← Rec.new fp6Defaults
  Rec.put rec "liveFallbackCount" (toString liveFallback)
  Rec.put rec "closedFallbackCount" (toString closedFallback)
  Rec.put rec "baseLiveLockDelta" (toString baseLiveLock)
  Rec.put rec "headLiveLockDelta" (toString headLiveLock)
  Rec.put rec "headLiveLeafWatchDelta" (toString headLiveLeafWatch)
  Rec.put rec "headLiveLeafUnwatchDelta" (toString headLiveLeafUnwatch)
  Rec.put rec "headLiveCancelWatchDelta" (toString headLiveCancelWatch)
  Rec.put rec "headLiveMutexNewDelta" (toString headLiveMutexNew)
  Rec.put rec "baseLiveOwnerWaitRegisterDelta" (toString baseLiveOWRegister)
  Rec.put rec "headLiveOwnerWaitRegisterDelta" (toString headLiveOWRegister)
  Rec.put rec "baseLiveOwnerWaitCommitDelta" (toString baseLiveOWCommit)
  Rec.put rec "headLiveOwnerWaitCommitDelta" (toString headLiveOWCommit)
  Rec.put rec "baseLiveOwnerWaitSealTotal" (toString baseLiveOWSeal)
  Rec.put rec "headLiveOwnerWaitSealTotal" (toString headLiveOWSeal)
  Rec.put rec "baseClosedLockDelta" (toString baseClosedLock)
  Rec.put rec "headClosedLockDelta" (toString headClosedLock)
  Rec.put rec "headClosedLeafWatchDelta" (toString headClosedLeafWatch)
  Rec.put rec "headClosedLeafUnwatchDelta" (toString headClosedLeafUnwatch)
  Rec.put rec "headClosedCancelWatchDelta" (toString headClosedCancelWatch)
  Rec.put rec "headClosedMutexNewDelta" (toString headClosedMutexNew)
  Rec.put rec "baseClosedOwnerWaitRegisterDelta" (toString baseClosedOWRegister)
  Rec.put rec "headClosedOwnerWaitRegisterDelta" (toString headClosedOWRegister)
  Rec.put rec "baseClosedOwnerWaitCommitDelta" (toString baseClosedOWCommit)
  Rec.put rec "headClosedOwnerWaitCommitDelta" (toString headClosedOWCommit)

  let curE ← Std.Mutex.new (none : Option Exec)
  let hc1 ← Runtime.HarnessClock.new
  let hc2 ← Runtime.HarnessClock.new
  let hc3 ← Runtime.HarnessClock.new
  let hc4 ← Runtime.HarnessClock.new
  let hc5 ← Runtime.HarnessClock.new
  let hc6 ← Runtime.HarnessClock.new
  let hc7 ← Runtime.HarnessClock.new
  let c1 := Runtime.HarnessClock.clock hc1
  let c2 := Runtime.HarnessClock.clock hc2
  let c3 := Runtime.HarnessClock.clock hc3
  let c4 := Runtime.HarnessClock.clock hc4
  let c5 := Runtime.HarnessClock.clock hc5
  let c6 := Runtime.HarnessClock.clock hc6
  let c7 := Runtime.HarnessClock.clock hc7
  let tok1 ← LeanIn.Task.Cancel.new
  let tok2 ← LeanIn.Task.Cancel.new
  let tok3 ← LeanIn.Task.Cancel.new
  let cell3 ← LeanIn.Task.Join.new (α := Unit)
  let handle3 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cell3 tok3
  let tok4 ← LeanIn.Task.Cancel.new
  let tok5 ← LeanIn.Task.Cancel.new
  let tok6 ← LeanIn.Task.Cancel.new
  let tok7 ← LeanIn.Task.Cancel.new

  let s1 ← Event.new; let fence1 ← Event.new; let liveDone ← Event.new; let ep1 ← Event.new
  let s2 ← Event.new; let ep2 ← Event.new
  let s3 ← Event.new; let fence3 ← Event.new
  let cancel3Done ← Event.new; let afterLate3 ← Event.new; let ep3 ← Event.new
  let s4 ← Event.new; let fence4 ← Event.new
  let close4Done ← Event.new; let afterLate4 ← Event.new; let ep4 ← Event.new
  let s5 ← Event.new; let data5Done ← Event.new; let afterClose5 ← Event.new; let ep5 ← Event.new
  let s6 ← Event.new; let ep6 ← Event.new
  let s7 ← Event.new; let ep7 ← Event.new

  let background : IO Unit := do
    Rec.put rec "ownerTid" (toString (← tidNow))
    -- Episode 1: live single receive, armed and fenced, then late data.
    runPinnedEpisode curE addr tok1 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s1
        pure ())
      let r1 ← recvDefault pc c1 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putClassHexLen rec "live" r1
        Rec.put rec "liveTid" (toString (← tidNow))
        Event.signal liveDone
        pure ())
      let r2 ← recvDefault pc c1 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putBytesOnly rec "late" r2
        Rec.put rec "lateTid" (toString (← tidNow))
        Event.signal ep1
        pure ())
      pure (.ok ()))
    -- Episode 2: no-loss remainder.
    runPinnedEpisode curE addr tok2 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s2
        pure ())
      let r1 ← recvDefault pc c2 8
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putBytesOnly rec "splitFirst" r1
        pure ())
      let r2 ← recvDefault pc c2 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putBytesOnly rec "splitRest" r2
        Event.signal ep2
        pure ())
      pure (.ok ()))
    -- Episode 3: parked caller ctx.cancel token cancelled by Task.Task.cancel.
    runPinnedEpisode curE addr tok3 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s3
        pure ())
      let r ← recvDefault pc c3 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putOutcomeErr rec "cancel" r
        Rec.put rec "cancelTid" (toString (← tidNow))
        Event.signal cancel3Done
        Event.wait afterLate3
        Event.signal ep3
        pure ())
      pure (.ok ()))
    -- Episode 4: owner close wins; late peer data is inert.
    let closeOutcome ← runPinnedEpisode curE addr tok4 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s4
        pure ())
      let r ← recvDefault pc c4 64
      pure (.ok r))
    putOutcomeErr rec "close" closeOutcome
    Rec.put rec "closeTid" (toString (← tidNow))
    Event.signal close4Done
    Event.wait afterLate4
    Event.signal ep4
    -- Episode 5: read wins before owner stop; no second result.
    runPinnedEpisode curE addr tok5 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s5
        pure ())
      let r ← recvDefault pc c5 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putClassHexLen rec "firstWin" r
        Event.signal data5Done
        Event.wait afterClose5
        Event.signal ep5
        pure ())
      pure (.ok ()))
    -- Episode 6: recvWith? owner-lane control through PinnedConn.route.run.
    runPinnedEpisode curE addr tok6 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s6
        pure ())
      let r ← runRouteWith pc c6 { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let putClass := fun (cls hex len : String) => do
          Rec.put rec "withqClass" cls
          Rec.put rec "withqHex" hex
          Rec.put rec "withqLen" len
          let _ ← bump rec "withqCount" 1
          pure ()
        match r with
        | .ok (.ok shape) =>
            match shape with
            | some (some b) => putClass "data" (hexBytes b) (toString b.size)
            | some none => putClass "eof" "" "0"
            | none => putClass "none" "" "0"
        | .ok (.error _) | .error _ => putClass "error" "" "0"
        Rec.put rec "withqTid" (toString (← tidNow))
        Event.signal ep6
        pure ())
      pure (.ok ()))
    -- Episode 7: admitted-lane post-stop receive through the sealed-table fallback.
    let postStopOutcome ← runPinnedEpisode curE addr tok7 (fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal s7
        let e ← currentExec curE
        LeanIn.Task.Cancel.cancel tok7
        Sched.Executor.stop e
        Rec.put rec "postStopStopping" (boolBit (← Sched.Executor.isStopping e))
        pure ())
      let r ← recvDefault pc c7 64
      pure (.ok r))
    putOutcomeErr rec "postStop" postStopOutcome
    Rec.put rec "postStopTid" (toString (← tidNow))
    Event.signal ep7

  let task ← IO.asTask background _root_.Task.Priority.dedicated

  -- Episode 1
  Event.wait s1
  let e1 ← currentExec curE
  pushFence e1 fence1
  Event.wait fence1
  let w ← peerWrite 0 "live-ok!"
  if w != 1 then throw (IO.userError "FP6: peer write live failed")
  Event.wait liveDone
  let w ← peerWrite 0 "late!"
  if w != 1 then throw (IO.userError "FP6: peer write late failed")
  Event.wait ep1
  let _ ← peerClose 0

  -- Episode 2
  Event.wait s2
  let w ← peerWrite 1 "0123456789abcdefghij"
  if w != 1 then throw (IO.userError "FP6: peer write split failed")
  Event.wait ep2
  let _ ← peerClose 1

  -- Episode 3
  Event.wait s3
  let e3 ← currentExec curE
  pushFence e3 fence3
  Event.wait fence3
  LeanIn.Task.Task.cancel handle3 (Runtime.sharedPush e3) ()
  Event.wait cancel3Done
  let w ← peerWrite 2 "late!"
  if w != 1 then throw (IO.userError "FP6: peer write late cancel failed")
  let cancelCount ← Rec.finding rec "cancelCount"
  Rec.put rec "cancelAfterLate" cancelCount
  Event.signal afterLate3
  Event.wait ep3
  let _ ← peerClose 2

  -- Episode 4
  Event.wait s4
  let e4 ← currentExec curE
  pushFence e4 fence4
  Event.wait fence4
  Sched.Executor.stop e4
  Event.wait close4Done
  let w ← peerWrite 3 "late!"
  if w != 1 then throw (IO.userError "FP6: peer write late close failed")
  let closeCount ← Rec.finding rec "closeCount"
  Rec.put rec "closeAfterLate" closeCount
  Event.signal afterLate4
  Event.wait ep4
  let _ ← peerClose 3

  -- Episode 5
  Event.wait s5
  let w ← peerWrite 4 "first-win"
  if w != 1 then throw (IO.userError "FP6: peer write first-win failed")
  Event.wait data5Done
  let e5 ← currentExec curE
  Sched.Executor.stop e5
  let firstWinCount ← Rec.finding rec "firstWinCount"
  Rec.put rec "firstWinAfterClose" firstWinCount
  Event.signal afterClose5
  Event.wait ep5
  let _ ← peerClose 4

  -- Episode 6
  Event.wait s6
  let w ← peerWrite 5 "withq-ok"
  if w != 1 then throw (IO.userError "FP6: peer write withq failed")
  Event.wait ep6
  let _ ← peerClose 5

  -- Episode 7
  Event.wait s7
  Event.wait ep7
  let _ ← peerClose 6

  match ← IO.wait task with
  | .ok () => pure ()
  | .error err => throw (IO.userError s!"FP6: background episodes failed: {errorText err}")
  emitRecord rec "FP6" fp6Keys
  pure 0

public def main (args : List String) : IO UInt32 := do
  let run : IO UInt32 := do
    match args with
    | ["measure", nStr] =>
        let n ← parseNatArg nStr
        runMeasure n
    | ["measure-live", nStr] =>
        let n ← parseNatArg nStr
        runLiveMeasure n
    | ["FP2", a, r, c, red] =>
        let a ← parseNatArg a
        let r ← parseNatArg r
        let c ← parseNatArg c
        let red ← parseBitArg red
        runFP2 a r c red
    | ["FP3", lw, lu, cw, lk, a, r, c, red] =>
        let lw ← parseNatArg lw
        let lu ← parseNatArg lu
        let cw ← parseNatArg cw
        let lk ← parseNatArg lk
        let a ← parseNatArg a
        let r ← parseNatArg r
        let c ← parseNatArg c
        let red ← parseBitArg red
        runFP3 lw lu cw lk a r c red
    | ["FP6", a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15, a16,
       a17, a18, a19, a20, a21, a22, a23, a24] =>
        let a1 ← parseNatArg a1
        let a2 ← parseNatArg a2
        let a3 ← parseNatArg a3
        let a4 ← parseNatArg a4
        let a5 ← parseNatArg a5
        let a6 ← parseNatArg a6
        let a7 ← parseNatArg a7
        let a8 ← parseNatArg a8
        let a9 ← parseNatArg a9
        let a10 ← parseNatArg a10
        let a11 ← parseNatArg a11
        let a12 ← parseNatArg a12
        let a13 ← parseNatArg a13
        let a14 ← parseNatArg a14
        let a15 ← parseNatArg a15
        let a16 ← parseNatArg a16
        let a17 ← parseNatArg a17
        let a18 ← parseNatArg a18
        let a19 ← parseNatArg a19
        let a20 ← parseNatArg a20
        let a21 ← parseNatArg a21
        let a22 ← parseNatArg a22
        let a23 ← parseNatArg a23
        let a24 ← parseNatArg a24
        runFP6 a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 a11 a12 a13 a14 a15 a16 a17 a18 a19 a20
          a21 a22 a23 a24
    | _ =>
        IO.eprintln "usage: pinned-recv-fastpath-contract measure <N> | measure-live <N> | FP2 <a> <r> <c> <bit> | FP3 <lw> <lu> <cw> <lock> <a> <r> <c> <bit> | FP6 <24 measurement values>"
        pure 2
  try
    run
  catch err =>
    IO.eprintln s!"pinnedRecvFastpath: setup failure: {errorText err}"
    pure 2

end PinnedRecvFastpathContract

public def main (args : List String) : IO UInt32 :=
  PinnedRecvFastpathContract.main args
