module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Runtime.Clock
import LeanIn.Sched.Executor
import LeanIn.Net.Error

open LeanIn

namespace PinnedOwnerLaneContract

@[extern "ol_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "ol_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "ol_peer_shutdown"] opaque peerShutdown (slot : UInt32) : IO UInt32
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

private abbrev RecvShape := Option (Option ByteArray)
private abbrev PinnedRecvShape := Except IO.Error RecvShape
private abbrev NetRecvShape := Except LeanIn.Net.Error RecvShape
private abbrev RouteRecvShape := Except IO.Error (Option ByteArray)
private abbrev RouteWithResult := Except IO.Error (Except LeanIn.Net.Error RecvShape)
private abbrev RouteAsyncResult := Except IO.Error (Except LeanIn.Net.Error (Option ByteArray))

private def shapeClass : RecvShape → String
  | some (some _) => "data"
  | some none     => "eof"
  | none          => "none"

private def recordShapeFull {ε : Type} (rec : Rec) (pfx : String) (size : Nat)
    (r : Except ε RecvShape) : IO Unit := do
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
  pure ()

private def recordShapeClassCount {ε : Type} (rec : Rec) (pfx : String)
    (r : Except ε RecvShape) : IO Unit := do
  let cls :=
    match r with
    | .ok s   => shapeClass s
    | .error _ => "error"
  Rec.put rec (pfx ++ "Class") cls
  let _ ← bump rec (pfx ++ "Count") 1
  pure ()

private def recordRouteFull (rec : Rec) (pfx : String) (size : Nat)
    (r : RouteRecvShape) : IO Unit := do
  let (cls, hex, len) :=
    match r with
    | .ok (some b) => ("data", hexBytes b, b.size)
    | .ok none     => ("eof", "", 0)
    | .error _     => ("error", "", 0)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "Hex") hex
  Rec.put rec (pfx ++ "Len") (toString len)
  Rec.put rec (pfx ++ "Size") (toString size)
  let _ ← bump rec (pfx ++ "Count") 1
  pure ()

private def recordRouteClassCount (rec : Rec) (pfx : String)
    (r : RouteRecvShape) : IO Unit := do
  let cls :=
    match r with
    | .ok (some _) => "data"
    | .ok none     => "eof"
    | .error _     => "error"
  Rec.put rec (pfx ++ "Class") cls
  let _ ← bump rec (pfx ++ "Count") 1
  pure ()

private def recordErrorFields (rec : Rec) (pfx : String) (r : NetRecvShape) : IO Unit := do
  let (cls, kind, detailLen) :=
    match r with
    | .ok (some (some _)) => ("data", "none", 0)
    | .ok (some none)     => ("eof", "none", 0)
    | .ok none            => ("none", "none", 0)
    | .error e            => ("error", netTag e, (netDetail e).toUTF8.size)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "ErrKind") kind
  Rec.put rec (pfx ++ "DetailLen") (toString detailLen)
  let _ ← bump rec (pfx ++ "Count") 1
  pure ()

private def recordRouteWithFull (rec : Rec) (pfx : String) (size : Nat)
    (r : RouteWithResult) : IO Unit := do
  match r with
  | .ok inner => recordShapeFull rec pfx size inner
  | .error _ =>
      Rec.put rec (pfx ++ "Class") "error"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "Size") (toString size)
      let _ ← bump rec (pfx ++ "Count") 1
      pure ()

private def recordRouteWithClassCount (rec : Rec) (pfx : String)
    (r : RouteWithResult) : IO Unit := do
  match r with
  | .ok inner => recordShapeClassCount rec pfx inner
  | .error _ =>
      Rec.put rec (pfx ++ "Class") "error"
      let _ ← bump rec (pfx ++ "Count") 1
      pure ()

private def recordRouteWithErrorFields (rec : Rec) (pfx : String)
    (r : RouteWithResult) : IO Unit := do
  match r with
  | .ok inner => recordErrorFields rec pfx inner
  | .error e =>
      Rec.put rec (pfx ++ "Class") "error"
      Rec.put rec (pfx ++ "ErrKind") "io"
      Rec.put rec (pfx ++ "DetailLen") (toString (errorText e).toUTF8.size)
      let _ ← bump rec (pfx ++ "Count") 1
      pure ()

private def recordAsyncRouteFull (rec : Rec) (pfx : String) (size : Nat)
    (r : RouteAsyncResult) : IO Unit := do
  let (cls, hex, len) :=
    match r with
    | .ok (.ok (some b)) => ("data", hexBytes b, b.size)
    | .ok (.ok none)     => ("eof", "", 0)
    | .ok (.error _)     => ("error", "", 0)
    | .error _           => ("error", "", 0)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "Hex") hex
  Rec.put rec (pfx ++ "Len") (toString len)
  Rec.put rec (pfx ++ "Size") (toString size)
  let _ ← bump rec (pfx ++ "Count") 1
  pure ()

private def recordAsyncRouteClassCount (rec : Rec) (pfx : String)
    (r : RouteAsyncResult) : IO Unit := do
  let cls :=
    match r with
    | .ok (.ok (some _)) => "data"
    | .ok (.ok none)     => "eof"
    | .ok (.error _)     => "error"
    | .error _           => "error"
  Rec.put rec (pfx ++ "Class") cls
  let _ ← bump rec (pfx ++ "Count") 1
  pure ()

private def awaitEAsync {ε α : Type} (a : LeanIn.Task.EAsync ε α) :
    LeanIn.Task.EAsync IO.Error (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def pinnedRouteRead (pc : Runtime.PinnedConn) (size : UInt64) :
    Runtime.Pinned RouteRecvShape :=
  Runtime.Pinned.handle
    (do
      let v ← Runtime.PinnedConn.recvOnDeliverRoute pc size
      pure (.ok v : RouteRecvShape))
    (fun e => pure (.error e : RouteRecvShape))

private def pinnedRecvQ (pc : Runtime.PinnedConn) (size : UInt64) :
    Runtime.Pinned PinnedRecvShape :=
  Runtime.Pinned.handle
    (do
      let v ← Runtime.PinnedConn.recv? pc size
      pure (.ok v : PinnedRecvShape))
    (fun e => pure (.error e : PinnedRecvShape))

private def pinnedRecvWith (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) : Runtime.Pinned NetRecvShape :=
  Runtime.Pinned.handle
    (do
      let r ← Runtime.PinnedConn.recvWithPinned pc clock controls
      pure r)
    (fun e => pure (.error (.io (errorText e)) : NetRecvShape))

private def runRouteWith (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) : Runtime.Pinned RouteWithResult :=
  Runtime.Pinned.handle
    ((Runtime.PinnedConn.route pc).run
      (fun pc' => awaitEAsync (Runtime.PinnedConn.recvWith? pc' clock controls)))
    (fun e => pure (.error e : RouteWithResult))

private def runRouteAsync (pc : Runtime.PinnedConn) (size : UInt64) :
    Runtime.Pinned RouteAsyncResult :=
  Runtime.Pinned.handle
    ((Runtime.PinnedConn.route pc).run
      (fun pc' => awaitEAsync (Runtime.PinnedConn.recvAsync pc' size)))
    (fun e => pure (.error e : RouteAsyncResult))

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
        throw (IO.userError "OWN12: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN12: route published no port")
  pure { port := port, task := task }

private def awaitRouteTask (route : Route) : IO (Except IO.Error Unit) := do
  match ← IO.wait route.task with
  | .ok outcome => pure outcome
  | .error err => throw (IO.userError ("OWN12: route task failed: " ++ errorText err))

private def checkWrite (slot : UInt32) (payload : String) (what : String) : IO Unit := do
  let ok ← peerWrite slot payload
  if ok != 1 then
    throw (IO.userError s!"{what}: peer write failed")

private def checkShutdown (slot : UInt32) (what : String) : IO Unit := do
  let ok ← peerShutdown slot
  if ok != 1 then
    throw (IO.userError s!"{what}: peer shutdown failed")

private def finishEpisode (e : Sched.Executor LeanIn.Task.Item 256) (route : Route)
    (slot : UInt32) : IO Unit := do
  Sched.Executor.stop e
  let _ ← awaitRouteTask route
  let _ ← peerClose slot
  pure ()

-- OWN12: owner-lane receive behavior caller -- recvOnDeliverRoute, recv?, recvWithPinned,
-- recvWith?, recvAsync exact/short/no-loss/EOF, close/stop/cancel first-wins, foreign refusal.
private def runOWN12 : IO UInt32 := do
  let rec ← Rec.new [
    ("routeOwnerTid", "none"), ("routeExactTid", "none"), ("routeShortTid", "none"),
    ("routeEofTid", "none"),
    ("routeExactClass", "none"), ("routeExactHex", ""), ("routeExactLen", "0"),
    ("routeExactSize", "0"), ("routeExactCount", "0"),
    ("routeShortClass", "none"), ("routeShortHex", ""), ("routeShortLen", "0"),
    ("routeShortSize", "0"), ("routeShortCount", "0"),
    ("routeEofClass", "none"), ("routeEofCount", "0"),
    ("recvQOwnerTid", "none"), ("recvQData1Tid", "none"), ("recvQData2Tid", "none"),
    ("recvQEofTid", "none"),
    ("recvQData1Class", "none"), ("recvQData1Hex", ""), ("recvQData1Len", "0"),
    ("recvQData1Size", "0"), ("recvQData1Count", "0"),
    ("recvQData2Class", "none"), ("recvQData2Hex", ""), ("recvQData2Len", "0"),
    ("recvQData2Size", "0"), ("recvQData2Count", "0"),
    ("recvQEofClass", "none"), ("recvQEofCount", "0"),
    ("withPOwnerTid", "none"), ("withPData1Tid", "none"), ("withPData2Tid", "none"),
    ("withPEofTid", "none"),
    ("withPData1Class", "none"), ("withPData1Hex", ""), ("withPData1Len", "0"),
    ("withPData1Size", "0"), ("withPData1Count", "0"),
    ("withPLateStopTokenSet", "0"), ("withPData1CountAfterStop", "0"),
    ("withPData2Class", "none"), ("withPData2Hex", ""), ("withPData2Len", "0"),
    ("withPData2Size", "0"), ("withPData2Count", "0"),
    ("withPEofClass", "none"), ("withPEofCount", "0"),
    ("withQOwnerTid", "none"), ("withQData1Tid", "none"), ("withQData2Tid", "none"),
    ("withQEofTid", "none"),
    ("withQData1Class", "none"), ("withQData1Hex", ""), ("withQData1Len", "0"),
    ("withQData1Size", "0"), ("withQData1Count", "0"),
    ("withQData2Class", "none"), ("withQData2Hex", ""), ("withQData2Len", "0"),
    ("withQData2Size", "0"), ("withQData2Count", "0"),
    ("withQEofClass", "none"), ("withQEofCount", "0"),
    ("asyncOwnerTid", "none"), ("asyncData1Tid", "none"), ("asyncData2Tid", "none"),
    ("asyncEofTid", "none"),
    ("asyncData1Class", "none"), ("asyncData1Hex", ""), ("asyncData1Len", "0"),
    ("asyncData1Size", "0"), ("asyncData1Count", "0"),
    ("asyncData2Class", "none"), ("asyncData2Hex", ""), ("asyncData2Len", "0"),
    ("asyncData2Size", "0"), ("asyncData2Count", "0"),
    ("asyncEofClass", "none"), ("asyncEofCount", "0"),
    ("closeOwnerTid", "none"), ("closeClass", "none"), ("closeErrKind", "none"),
    ("closeDetailLen", "0"), ("closeCount", "0"),
    ("stopOwnerTid", "none"), ("stopClass", "none"), ("stopErrKind", "none"),
    ("stopDetailLen", "0"), ("stopCount", "0"),
    ("cancelOwnerTid", "none"), ("cancelClass", "none"), ("cancelErrKind", "none"),
    ("cancelDetailLen", "0"), ("cancelCount", "0"), ("cancelTokenSet", "0"),
    ("keepClass", "none"), ("keepHex", ""), ("keepLen", "0"), ("keepSize", "0"),
    ("keepCount", "0"), ("keepTid", "none"),
    ("withQCancelClass", "none"), ("withQCancelErrKind", "none"),
    ("withQCancelDetailLen", "0"), ("withQCancelCount", "0"),
    ("foreignOwnerTid", "none"), ("foreignCallerTid", "none"), ("foreignBodyTid", "none"),
    ("foreignSettlement", "none"), ("foreignClass", "none"), ("foreignErrKind", "none"),
    ("foreignDetailLen", "0"), ("foreignCount", "0"), ("done", "1")]

  -- Episode A: recvOnDeliverRoute exact/short/no-loss/EOF.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let gate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeOwnerTid" (toString t)
        Event.wait gate
        pure ())
      let r1 ← pinnedRouteRead pc 8
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeExactTid" (toString t)
        recordRouteFull rec "routeExact" 8 r1
        pure ())
      let r2 ← pinnedRouteRead pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeShortTid" (toString t)
        recordRouteFull rec "routeShort" 64 r2
        pure ())
      let r3 ← pinnedRouteRead pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeEofTid" (toString t)
        recordRouteClassCount rec "routeEof" r3
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 A: peer connect failed")
    checkWrite slot "OWN12-abcd-efgh" "OWN12 A"
    checkShutdown slot "OWN12 A"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode B: recv? data/short/no-loss/EOF.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let gate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQOwnerTid" (toString t)
        Event.wait gate
        pure ())
      let r1 ← pinnedRecvQ pc 4
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQData1Tid" (toString t)
        recordShapeFull rec "recvQData1" 4 r1
        pure ())
      let r2 ← pinnedRecvQ pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQData2Tid" (toString t)
        recordShapeFull rec "recvQData2" 64 r2
        pure ())
      let r3 ← pinnedRecvQ pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQEofTid" (toString t)
        recordShapeClassCount rec "recvQEof" r3
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 B: peer connect failed")
    checkWrite slot "recv?-ok" "OWN12 B"
    checkShutdown slot "OWN12 B"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode C: recvWithPinned default no-controls data, short, EOF, read-win vs late stop.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let gate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPOwnerTid" (toString t)
        Event.wait gate
        pure ())
      let stop ← Runtime.PinnedConn.liftIO (α := LeanIn.Task.Task Unit) (do
        let cell ← LeanIn.Task.Join.new (α := Unit)
        let tok ← LeanIn.Task.Cancel.new
        pure (LeanIn.Task.Task.mk cell tok))
      let r1 ← pinnedRecvWith pc clock { size := 4, deadline := none, stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPData1Tid" (toString t)
        recordShapeFull rec "withPData1" 4 r1
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
        Rec.put rec "withPLateStopTokenSet"
          (boolBit (← LeanIn.Task.Cancel.isSet stop.token))
        Rec.put rec "withPData1CountAfterStop" (← Rec.finding rec "withPData1Count")
        pure ())
      let r2 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPData2Tid" (toString t)
        recordShapeFull rec "withPData2" 64 r2
        pure ())
      let r3 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPEofTid" (toString t)
        recordShapeClassCount rec "withPEof" r3
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 C: peer connect failed")
    checkWrite slot "withp-a" "OWN12 C"
    checkShutdown slot "OWN12 C"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode D: recvWith? through PinnedConn.route.run / awaitOp default no-controls.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let gate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withQOwnerTid" (toString t)
        Event.wait gate
        pure ())
      let r1 ← runRouteWith pc clock { size := 4, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withQData1Tid" (toString t)
        recordRouteWithFull rec "withQData1" 4 r1
        pure ())
      let r2 ← runRouteWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withQData2Tid" (toString t)
        recordRouteWithFull rec "withQData2" 64 r2
        pure ())
      let r3 ← runRouteWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withQEofTid" (toString t)
        recordRouteWithClassCount rec "withQEof" r3
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 D: peer connect failed")
    checkWrite slot "withq" "OWN12 D"
    checkShutdown slot "OWN12 D"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode F: recvAsync through PinnedConn.route.run.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let gate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "asyncOwnerTid" (toString t)
        Event.wait gate
        pure ())
      let r1 ← runRouteAsync pc 4
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "asyncData1Tid" (toString t)
        recordAsyncRouteFull rec "asyncData1" 4 r1
        pure ())
      let r2 ← runRouteAsync pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "asyncData2Tid" (toString t)
        recordAsyncRouteFull rec "asyncData2" 64 r2
        pure ())
      let r3 ← runRouteAsync pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "asyncEofTid" (toString t)
        recordAsyncRouteClassCount rec "asyncEof" r3
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 F: peer connect failed")
    checkWrite slot "async-ok" "OWN12 F"
    checkShutdown slot "OWN12 F"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode E1: explicit PinnedConn.close then recvWithPinned typed error.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "closeOwnerTid" (toString t)
        pure ())
      let _ ← Runtime.PinnedConn.close pc
      let r ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        recordErrorFields rec "close" r
        Event.signal done
        resume (.value ()))
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 E1: peer connect failed")
    Event.wait done
    finishEpisode e route slot

  -- Episode E2: parked recvWithPinned settled by coordinator Sched.Executor.stop with typed .closed.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let recvStarted ← Event.new
    let fenceEv ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "stopOwnerTid" (toString t)
        Event.signal recvStarted
        pure ())
      let r ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let cls :=
        match r with
        | .ok _ => "OWN12-stop:ok"
        | .error err =>
            "OWN12-stop:err:" ++ netTag err ++ ":" ++
              toString (netDetail err).toUTF8.size
      throw (IO.userError cls)
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 E2: peer connect failed")
    Event.wait recvStarted
    match ← Sched.Executor.tryPushPinnedRaw e 0
        (LeanIn.Task.Item.ofAction (Event.signal fenceEv)) with
    | .accepted => pure ()
    | .refused => throw (IO.userError "OWN12 E2: stop fence push refused")
    Event.wait fenceEv
    Sched.Executor.stop e
    let outcome ← awaitRouteTask route
    match outcome with
    | .error (.userError msg) =>
        if msg == "OWN12-stop:err:closed:0" then
          Rec.put rec "stopClass" "error"
          Rec.put rec "stopErrKind" "closed"
          Rec.put rec "stopDetailLen" "0"
          let _ ← bump rec "stopCount" 1
          pure ()
        else
          Rec.put rec "stopClass" "none"
          Rec.put rec "stopErrKind" "none"
          Rec.put rec "stopDetailLen" "0"
    | _ =>
        Rec.put rec "stopClass" "none"
        Rec.put rec "stopErrKind" "none"
        Rec.put rec "stopDetailLen" "0"
    let _ ← peerClose slot

  -- Episode E3: cancel ready first-wins + recvWith? cancel + no-loss bytes after canceled consumer.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let cancelGate ← Event.new
    let afterWriteGate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "cancelOwnerTid" (toString t)
        pure ())
      let stop ← Runtime.PinnedConn.liftIO (α := LeanIn.Task.Task Unit) (do
        let cell ← LeanIn.Task.Join.new (α := Unit)
        let tok ← LeanIn.Task.Cancel.new
        pure (LeanIn.Task.Task.mk cell tok))
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
        Rec.put rec "cancelTokenSet" (boolBit (← LeanIn.Task.Cancel.isSet stop.token))
        pure ())
      let r1 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordErrorFields rec "cancel" r1
        pure ())
      let r2 ← runRouteWith pc clock { size := 64, deadline := none, stop := some stop }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordRouteWithErrorFields rec "withQCancel" r2
        Event.signal cancelGate
        Event.wait afterWriteGate
        pure ())
      let r3 ← pinnedRouteRead pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "keepTid" (toString t)
        recordRouteFull rec "keep" 64 r3
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 E3: peer connect failed")
    Event.wait cancelGate
    checkWrite slot "OWN12-keep" "OWN12 E3"
    Event.signal afterWriteGate
    Event.wait done
    finishEpisode e route slot

  -- Episode E4: foreign-lane recvWithPinned refusal typed .io.
  do
    let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let pcReady ← Event.new
    let foreignDone ← Event.new
    let ownerDone ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "foreignOwnerTid" (toString t)
        pcCell.atomically do set (some pc)
        Event.signal pcReady
        pure ())
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait foreignDone)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Event.signal ownerDone
        pure ())
      pure ()
    let route ← startRoute e1 body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN12 E4: peer connect failed")
    Event.wait pcReady
    let some pc ← pcCell.atomically do pure (← get)
      | throw (IO.userError "OWN12 E4: handler recorded no PinnedConn")
    let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc2 ← Runtime.HarnessClock.new
    let clock2 := Runtime.HarnessClock.clock hc2
    let foreignCaller : LeanIn.Task.Async Unit := do
      let ctid ← LeanIn.Task.Async.ofIO tidNow
      LeanIn.Task.Async.ofIO (Rec.put rec "foreignCallerTid" (toString ctid))
      let foreignBody : Runtime.Pinned Unit := do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let t ← tidNow
          Rec.put rec "foreignBodyTid" (toString t)
          pure ())
        let r ← pinnedRecvWith pc clock2 { size := 64, deadline := none, stop := none }
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          recordErrorFields rec "foreign" r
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
    let _ ← awaitRouteTask route
    let _ ← peerClose slot

  emitRecord rec "OWN12" [
    "routeOwnerTid", "routeExactTid", "routeShortTid", "routeEofTid",
    "routeExactClass", "routeExactHex", "routeExactLen", "routeExactSize", "routeExactCount",
    "routeShortClass", "routeShortHex", "routeShortLen", "routeShortSize", "routeShortCount",
    "routeEofClass", "routeEofCount",
    "recvQOwnerTid", "recvQData1Tid", "recvQData2Tid", "recvQEofTid",
    "recvQData1Class", "recvQData1Hex", "recvQData1Len", "recvQData1Size", "recvQData1Count",
    "recvQData2Class", "recvQData2Hex", "recvQData2Len", "recvQData2Size", "recvQData2Count",
    "recvQEofClass", "recvQEofCount",
    "withPOwnerTid", "withPData1Tid", "withPData2Tid", "withPEofTid",
    "withPData1Class", "withPData1Hex", "withPData1Len", "withPData1Size", "withPData1Count",
    "withPLateStopTokenSet", "withPData1CountAfterStop",
    "withPData2Class", "withPData2Hex", "withPData2Len", "withPData2Size", "withPData2Count",
    "withPEofClass", "withPEofCount",
    "withQOwnerTid", "withQData1Tid", "withQData2Tid", "withQEofTid",
    "withQData1Class", "withQData1Hex", "withQData1Len", "withQData1Size", "withQData1Count",
    "withQData2Class", "withQData2Hex", "withQData2Len", "withQData2Size", "withQData2Count",
    "withQEofClass", "withQEofCount",
    "asyncOwnerTid", "asyncData1Tid", "asyncData2Tid", "asyncEofTid",
    "asyncData1Class", "asyncData1Hex", "asyncData1Len", "asyncData1Size", "asyncData1Count",
    "asyncData2Class", "asyncData2Hex", "asyncData2Len", "asyncData2Size", "asyncData2Count",
    "asyncEofClass", "asyncEofCount",
    "closeOwnerTid", "closeClass", "closeErrKind", "closeDetailLen", "closeCount",
    "stopOwnerTid", "stopClass", "stopErrKind", "stopDetailLen", "stopCount",
    "cancelOwnerTid", "cancelClass", "cancelErrKind", "cancelDetailLen", "cancelCount",
    "cancelTokenSet",
    "keepClass", "keepHex", "keepLen", "keepSize", "keepCount", "keepTid",
    "withQCancelClass", "withQCancelErrKind", "withQCancelDetailLen", "withQCancelCount",
    "foreignOwnerTid", "foreignCallerTid", "foreignBodyTid", "foreignSettlement",
    "foreignClass", "foreignErrKind", "foreignDetailLen", "foreignCount", "done"]
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN12"] => runOWN12
  | _ =>
      IO.eprintln "usage: OWN12"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
