module

import LeanIn.Runtime.Net
import LeanIn.Async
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

private def emitRecord (rec : Rec) (caseId : String) (keys : List String) : IO Unit := do
  let line ← Rec.rowLine rec s!"record:pinnedOwnerLane|case={caseId}" keys
  IO.println line
  (← IO.getStdout).flush

private abbrev RecvShape := Option (Option ByteArray)
private abbrev NetRecvShape := Except LeanIn.Net.Error RecvShape
private abbrev RouteRecvShape := Except IO.Error (Option ByteArray)
private abbrev RouteWithResult := Except IO.Error (Except LeanIn.Net.Error RecvShape)
private abbrev RouteAsyncResult := Except IO.Error (Except LeanIn.Net.Error (Option ByteArray))

private def shapeClass : RecvShape → String
  | some (some _) => "data"
  | some none     => "eof"
  | none          => "none"

private def shapeClassOf {ε : Type} (r : Except ε RecvShape) : String :=
  match r with
  | .ok s    => shapeClass s
  | .error _ => "error"

private def routeShapeClass (r : RouteRecvShape) : String :=
  match r with
  | .ok (some _) => "data"
  | .ok none     => "eof"
  | .error _     => "error"

private def routeWithClass (r : RouteWithResult) : String :=
  match r with
  | .ok inner => shapeClassOf inner
  | .error _  => "error"

private def asyncRouteClass (r : RouteAsyncResult) : String :=
  match r with
  | .ok (.ok (some _)) => "data"
  | .ok (.ok none)     => "eof"
  | _                  => "error"

private def putRecvFull {ε : Type} (rec : Rec) (pfx : String) (size : Nat)
    (r : Except ε RecvShape) : IO Unit := do
  match r with
  | .ok (some (some b)) =>
      Rec.put rec (pfx ++ "Class") "data"
      Rec.put rec (pfx ++ "Hex") (hexBytes b)
      Rec.put rec (pfx ++ "Len") (toString b.size)
  | .ok (some none) =>
      Rec.put rec (pfx ++ "Class") "eof"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
  | .ok none =>
      Rec.put rec (pfx ++ "Class") "none"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
  | .error _ =>
      Rec.put rec (pfx ++ "Class") "error"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
  Rec.put rec (pfx ++ "Size") (toString size)

private def putRouteFull (rec : Rec) (pfx : String) (size : Nat)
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

private def putRouteWithFull (rec : Rec) (pfx : String) (size : Nat)
    (r : RouteWithResult) : IO Unit := do
  match r with
  | .ok inner => putRecvFull rec pfx size inner
  | .error _ =>
      Rec.put rec (pfx ++ "Class") "error"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "Size") (toString size)

private def putAsyncRouteFull (rec : Rec) (pfx : String) (size : Nat)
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

private def recordNetErrorFields (rec : Rec) (pfx : String) (r : NetRecvShape) : IO Unit := do
  let (cls, kind, detailLen) :=
    match r with
    | .ok (some (some _)) => ("data", "none", 0)
    | .ok (some none)     => ("eof", "none", 0)
    | .ok none            => ("none", "none", 0)
    | .error e            => ("error", netTag e, (netDetail e).toUTF8.size)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "ErrKind") kind
  Rec.put rec (pfx ++ "DetailLen") (toString detailLen)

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
    Runtime.Pinned (Except IO.Error RecvShape) :=
  Runtime.Pinned.handle
    (do
      let v ← Runtime.PinnedConn.recv? pc size
      pure (.ok v : Except IO.Error RecvShape))
    (fun e => pure (.error e : Except IO.Error RecvShape))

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
        throw (IO.userError "OWN13: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN13: route published no port")
  pure { port := port, task := task }

private def awaitRouteTask (route : Route) : IO (Except IO.Error Unit) := do
  match ← IO.wait route.task with
  | .ok outcome => pure outcome
  | .error err => throw (IO.userError ("OWN13: route task failed: " ++ errorText err))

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

private def pinnedTakenSum (e : Sched.Executor LeanIn.Task.Item 256) : IO Nat := do
  let s ← Sched.Executor.snapshot e
  pure (s.pinnedTaken.foldl (fun a b => a + b) 0)

private def asyncRecvClass : Except LeanIn.Net.Error (Option ByteArray) → String
  | .ok (some _) => "data"
  | .ok none     => "eof"
  | .error _     => "error"

private def putAsyncRecvFull (rec : Rec) (pfx : String) (size : Nat)
    (r : Except LeanIn.Net.Error (Option ByteArray)) : IO Unit := do
  let (cls, hex, len) :=
    match r with
    | .ok (some b) => ("data", hexBytes b, b.size)
    | .ok none     => ("eof", "", 0)
    | .error _     => ("error", "", 0)
  Rec.put rec (pfx ++ "Class") cls
  Rec.put rec (pfx ++ "Hex") hex
  Rec.put rec (pfx ++ "Len") (toString len)
  Rec.put rec (pfx ++ "Size") (toString size)

private def setBefore (e : Sched.Executor LeanIn.Task.Item 256)
    (cell : Std.Mutex (Option Nat)) : IO Unit := do
  let b ← pinnedTakenSum e
  cell.atomically do set (some b)

private def putDelta (e : Sched.Executor LeanIn.Task.Item 256)
    (cell : Std.Mutex (Option Nat)) (rec : Rec) (key : String) : IO Unit := do
  let b? ← cell.atomically do pure (← get)
  let a ← pinnedTakenSum e
  match b? with
  | some b => Rec.put rec key (toString (a - b))
  | none   => Rec.put rec key "none"

private async def compiledWithRun (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) (total : Nat) (i : Nat)
    (acc : ByteArray) : ByteArray := do
  if i < total then
    let r : Except LeanIn.Net.Error RecvShape :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvWith? c clock controls))
    match r with
    | .ok (some (some b)) =>
        if b.size == 8 then
          let i := i + 1
          let acc := acc ++ b
          recurse
        else
          throw (IO.userError "OWN13 compiledWith: read returned an unexpected byte count")
    | .ok (some none) =>
        throw (IO.userError "OWN13 compiledWith: read reached EOF early")
    | .ok none =>
        throw (IO.userError "OWN13 compiledWith: read returned none")
    | .error _ =>
        throw (IO.userError "OWN13 compiledWith: read failed")
  else
    return acc

private async def compiledWithEpisode (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (e : Sched.Executor LeanIn.Task.Item 256) (rec : Rec)
    (beforeCell : Std.Mutex (Option Nat)) (pfx : String) (n : Nat) : Nat := do
  let w : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 1, deadline := none, stop := none }))
  (do Rec.put rec (pfx ++ "WarmClass") (shapeClassOf w))
  match w with
  | .ok (some (some b)) =>
      if b.size == 1 then
        (do pure ())
      else
        throw (IO.userError "OWN13 compiledWith: warm-up returned an unexpected byte count")
  | _ =>
      throw (IO.userError "OWN13 compiledWith: warm-up did not return one byte")
  (do setBefore e beforeCell)
  let got : ByteArray :=
    await (compiledWithRun.run c push clock
      { size := 8, deadline := none, stop := none } n 0 ByteArray.empty)
  (do
    Rec.put rec (pfx ++ "Tid") (toString (← tidNow))
    putDelta e beforeCell rec (pfx ++ "Delta")
    Rec.put rec (pfx ++ "Class") "data"
    Rec.put rec (pfx ++ "Hex") (hexBytes got)
    Rec.put rec (pfx ++ "Len") (toString got.size)
    Rec.put rec (pfx ++ "Size") "8")
  (do setBefore e beforeCell)
  let e1 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 8, deadline := none, stop := none }))
  (do
    Rec.put rec (pfx ++ "EofClass") (shapeClassOf e1)
    putDelta e beforeCell rec (pfx ++ "EofDelta"))
  (do setBefore e beforeCell)
  let e2 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 8, deadline := none, stop := none }))
  (do
    Rec.put rec (pfx ++ "EofAgainClass") (shapeClassOf e2)
    putDelta e beforeCell rec (pfx ++ "EofAgainDelta"))
  return n

private async def compiledAsyncRun (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (total : Nat) (i : Nat)
    (acc : ByteArray) : ByteArray := do
  if i < total then
    let r : Except LeanIn.Net.Error (Option ByteArray) :=
      await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 8))
    match r with
    | .ok (some b) =>
        if b.size == 8 then
          let i := i + 1
          let acc := acc ++ b
          recurse
        else
          throw (IO.userError "OWN13 compiledAsync: read returned an unexpected byte count")
    | .ok none =>
        throw (IO.userError "OWN13 compiledAsync: read reached EOF early")
    | .error _ =>
        throw (IO.userError "OWN13 compiledAsync: read failed")
  else
    return acc

private async def compiledAsyncEpisode (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (e : Sched.Executor LeanIn.Task.Item 256) (rec : Rec)
    (beforeCell : Std.Mutex (Option Nat)) (pfx : String) (n : Nat) : Nat := do
  let w : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 1))
  (do Rec.put rec (pfx ++ "WarmClass") (asyncRecvClass w))
  match w with
  | .ok (some b) =>
      if b.size == 1 then
        (do pure ())
      else
        throw (IO.userError "OWN13 compiledAsync: warm-up returned an unexpected byte count")
  | _ =>
      throw (IO.userError "OWN13 compiledAsync: warm-up did not return one byte")
  (do setBefore e beforeCell)
  let got : ByteArray := await (compiledAsyncRun.run c push n 0 ByteArray.empty)
  (do
    Rec.put rec (pfx ++ "Tid") (toString (← tidNow))
    putDelta e beforeCell rec (pfx ++ "Delta")
    Rec.put rec (pfx ++ "Class") "data"
    Rec.put rec (pfx ++ "Hex") (hexBytes got)
    Rec.put rec (pfx ++ "Len") (toString got.size)
    Rec.put rec (pfx ++ "Size") "8")
  (do setBefore e beforeCell)
  let e1 : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 8))
  (do
    Rec.put rec (pfx ++ "EofClass") (asyncRecvClass e1)
    putDelta e beforeCell rec (pfx ++ "EofDelta"))
  (do setBefore e beforeCell)
  let e2 : Except LeanIn.Net.Error (Option ByteArray) :=
    await (LeanIn.Async.awaitOp push (Runtime.PinnedConn.recvAsync c 8))
  (do
    Rec.put rec (pfx ++ "EofAgainClass") (asyncRecvClass e2)
    putDelta e beforeCell rec (pfx ++ "EofAgainDelta"))
  return n

private async def compiledCtrlEpisode (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (e : Sched.Executor LeanIn.Task.Item 256) (rec : Rec)
    (beforeCell : Std.Mutex (Option Nat)) (stop : LeanIn.Task.Task Unit) : Unit := do
  let w : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 1, deadline := none, stop := none }))
  (do Rec.put rec "compiledCtrlWarmClass" (shapeClassOf w))
  match w with
  | .ok (some (some b)) =>
      if b.size == 1 then
        (do pure ())
      else
        throw (IO.userError "OWN13 compiledCtrl: warm-up returned an unexpected byte count")
  | _ =>
      throw (IO.userError "OWN13 compiledCtrl: warm-up did not return one byte")
  (do setBefore e beforeCell)
  let r1 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 64, deadline := none, stop := some stop }))
  (do
    recordNetErrorFields rec "compiledCtrl" r1
    putDelta e beforeCell rec "compiledCtrlDelta")
  (do setBefore e beforeCell)
  let r2 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 64, deadline := none, stop := none }))
  (do
    Rec.put rec "compiledCtrlTid" (toString (← tidNow))
    putRecvFull rec "compiledCtrlRetain" 64 r2
    putDelta e beforeCell rec "compiledCtrlRetainDelta")
  return ()

private async def compiledFbEpisode (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (e : Sched.Executor LeanIn.Task.Item 256) (rec : Rec)
    (beforeCell : Std.Mutex (Option Nat)) : Unit := do
  (do setBefore e beforeCell)
  let r : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 64, deadline := none, stop := none }))
  (do
    Rec.put rec "compiledFbTid" (toString (← tidNow))
    putRecvFull rec "compiledFb" 64 r
    putDelta e beforeCell rec "compiledFbDelta")
  return ()

private async def compiledLoweringControls (c : Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : Runtime.Clock)
    (e : Sched.Executor LeanIn.Task.Item 256) (rec : Rec)
    (beforeCell : Std.Mutex (Option Nat)) (other : Runtime.PinnedConn) : Nat := do
  let w : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c clock { size := 1, deadline := none, stop := none }))
  (do Rec.put rec "lowerWarmClass" (shapeClassOf w))
  match w with
  | .ok (some (some b)) =>
      if b.size == 1 then
        (do pure ())
      else
        throw (IO.userError "OWN13 lower: warm-up returned an unexpected byte count")
  | _ =>
      throw (IO.userError "OWN13 lower: warm-up did not return one byte")
  let storedOp := Runtime.PinnedConn.recvWith? c clock
    { size := 4, deadline := none, stop := none }
  (do setBefore e beforeCell)
  let r1 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push storedOp)
  (do
    Rec.put rec "lowerStoredTid" (toString (← tidNow))
    putRecvFull rec "lowerStored" 4 r1
    putDelta e beforeCell rec "lowerStoredDelta")
  let c2 := c
  (do setBefore e beforeCell)
  let r2 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? c2 clock { size := 4, deadline := none, stop := none }))
  (do
    Rec.put rec "lowerAliasedTid" (toString (← tidNow))
    putRecvFull rec "lowerAliased" 4 r2
    putDelta e beforeCell rec "lowerAliasedDelta")
  (do setBefore e beforeCell)
  let r3 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      ((Runtime.PinnedConn.recvWith? c clock { size := 4, deadline := none, stop := none } :
        LeanIn.Task.EAsync LeanIn.Net.Error RecvShape)))
  (do
    Rec.put rec "lowerAscribedTid" (toString (← tidNow))
    putRecvFull rec "lowerAscribed" 4 r3
    putDelta e beforeCell rec "lowerAscribedDelta")
  (do setBefore e beforeCell)
  let r4 : Except LeanIn.Net.Error RecvShape :=
    await (LeanIn.Async.awaitOp push
      (Runtime.PinnedConn.recvWith? other clock { size := 4, deadline := none, stop := none }))
  (do
    Rec.put rec "lowerDiffPcTid" (toString (← tidNow))
    putRecvFull rec "lowerDiffPc" 4 r4
    putDelta e beforeCell rec "lowerDiffPcDelta")
  return 4

private def runCompiledWithCase (rec : Rec) (pfx : String) (n : Nat)
    (payload : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let gate ← Event.new
  let done ← Event.new
  let beforeCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec (pfx ++ "OwnerTid") (toString (← tidNow))
      Event.wait gate
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => compiledWithEpisode pc' (Runtime.sharedPush e) clock e rec beforeCell pfx n)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.signal done)
    pure ()
  let route ← startRoute e body
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then throw (IO.userError s!"OWN13 {pfx}: peer connect failed")
  checkWrite slot payload pfx
  checkShutdown slot pfx
  Event.signal gate
  Event.wait done
  finishEpisode e route slot

private def runCompiledAsyncCase (rec : Rec) (pfx : String) (n : Nat)
    (payload : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let gate ← Event.new
  let done ← Event.new
  let beforeCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec (pfx ++ "OwnerTid") (toString (← tidNow))
      Event.wait gate
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => compiledAsyncEpisode pc' (Runtime.sharedPush e) e rec beforeCell pfx n)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.signal done)
    pure ()
  let route ← startRoute e body
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then throw (IO.userError s!"OWN13 {pfx}: peer connect failed")
  checkWrite slot payload pfx
  checkShutdown slot pfx
  Event.signal gate
  Event.wait done
  finishEpisode e route slot

private def runCompiledCtrlCase (rec : Rec) (payload : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let gate ← Event.new
  let done ← Event.new
  let beforeCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec "compiledCtrlOwnerTid" (toString (← tidNow))
      Event.wait gate
      pure ())
    let stop ← Runtime.PinnedConn.liftIO (α := LeanIn.Task.Task Unit) (do
      let cell ← LeanIn.Task.Join.new (α := Unit)
      let tok ← LeanIn.Task.Cancel.new
      pure (LeanIn.Task.Task.mk cell tok))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => compiledCtrlEpisode pc' (Runtime.sharedPush e) clock e rec beforeCell stop)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.signal done)
    pure ()
  let route ← startRoute e body
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then throw (IO.userError "OWN13 compiledCtrl: peer connect failed")
  checkWrite slot payload "OWN13 compiledCtrl"
  checkShutdown slot "OWN13 compiledCtrl"
  Event.signal gate
  Event.wait done
  finishEpisode e route slot

private def runCompiledFbCase (rec : Rec) (payload : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let fbReady ← Event.new
  let fenceEv ← Event.new
  let done ← Event.new
  let beforeCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec "compiledFbOwnerTid" (toString (← tidNow))
      Event.signal fbReady
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => compiledFbEpisode pc' (Runtime.sharedPush e) clock e rec beforeCell)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.signal done)
    pure ()
  let route ← startRoute e body
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then throw (IO.userError "OWN13 compiledFb: peer connect failed")
  Event.wait fbReady
  match ← Sched.Executor.tryPushPinnedRaw e 0
      (LeanIn.Task.Item.ofAction (do
        Rec.put rec "compiledFbFence" "1"
        Event.signal fenceEv)) with
  | .accepted => pure ()
  | .refused => throw (IO.userError "OWN13 compiledFb: fence push refused")
  Event.wait fenceEv
  checkWrite slot payload "OWN13 compiledFb"
  checkShutdown slot "OWN13 compiledFb"
  Event.wait done
  finishEpisode e route slot

private def runLoweringCase (rec : Rec) (payload : String) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let gate ← Event.new
  let done ← Event.new
  let beforeCell ← Std.Mutex.new (none : Option Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec "lowerOwnerTid" (toString (← tidNow))
      Event.wait gate
      pure ())
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => compiledLoweringControls pc' (Runtime.sharedPush e) clock e rec beforeCell pc')
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.signal done)
    pure ()
  let route ← startRoute e body
  let slot ← peerConnect route.port.toUInt32
  if slot == 0xffffffff then throw (IO.userError "OWN13 lower: peer connect failed")
  checkWrite slot payload "OWN13 lower"
  checkShutdown slot "OWN13 lower"
  Event.signal gate
  Event.wait done
  finishEpisode e route slot


private def own13Keys : List String := [
  "routeOwnerTid", "routeWarmClass", "routeExactTid", "routeExactClass",
  "routeExactHex", "routeExactLen", "routeExactSize", "routeExactDelta",
  "routeShortTid", "routeShortClass", "routeShortHex", "routeShortLen",
  "routeShortSize", "routeShortDelta", "routeEofTid", "routeEofClass",
  "routeEofDelta",
  "recvQOwnerTid", "recvQWarmClass", "recvQData1Tid", "recvQData1Class",
  "recvQData1Hex", "recvQData1Len", "recvQData1Size", "recvQData1Delta",
  "recvQData2Tid", "recvQData2Class", "recvQData2Hex", "recvQData2Len",
  "recvQData2Size", "recvQData2Delta", "recvQEofTid", "recvQEofClass",
  "recvQEofDelta",
  "withPOwnerTid", "withPWarmClass", "withPData1Tid", "withPData1Class",
  "withPData1Hex", "withPData1Len", "withPData1Size", "withPData1Delta",
  "withPData2Tid", "withPData2Class", "withPData2Hex", "withPData2Len",
  "withPData2Size", "withPData2Delta", "withPEofTid", "withPEofClass",
  "withPEofDelta", "withPEofAgainClass", "withPEofAgainDelta",
  "withQOwnerTid", "withQData1Tid", "withQData1Class", "withQData1Hex",
  "withQData1Len", "withQData1Size", "withQData2Tid", "withQData2Class",
  "withQData2Hex", "withQData2Len", "withQData2Size", "withQEofTid",
  "withQEofClass",
  "asyncOwnerTid", "asyncData1Tid", "asyncData1Class", "asyncData1Hex",
  "asyncData1Len", "asyncData1Size", "asyncData2Tid", "asyncData2Class",
  "asyncData2Hex", "asyncData2Len", "asyncData2Size", "asyncEofTid",
  "asyncEofClass",
  "fallbackOwnerTid", "fallbackClass", "fallbackHex", "fallbackLen",
  "fallbackSize", "fallbackDelta", "fallbackFence",
  "controlsOwnerTid", "controlsClass", "controlsErrKind", "controlsDetailLen",
  "controlsDelta", "controlsRetainTid", "controlsRetainClass",
  "controlsRetainHex", "controlsRetainLen", "controlsRetainSize",
  "controlsRetainDelta",
  "closedOwnerTid", "closedClass", "closedErrKind", "closedDetailLen",
  "closedDelta",
  "foreignOwnerTid", "foreignCallerTid", "foreignBodyTid", "foreignSettlement",
  "foreignClass", "foreignErrKind", "foreignDetailLen",
  "compiledWithN1OwnerTid", "compiledWithN1WarmClass", "compiledWithN1Tid",
  "compiledWithN1Class", "compiledWithN1Hex", "compiledWithN1Len",
  "compiledWithN1Size", "compiledWithN1Delta", "compiledWithN1EofClass",
  "compiledWithN1EofDelta", "compiledWithN1EofAgainClass",
  "compiledWithN1EofAgainDelta",
  "compiledWithN4OwnerTid", "compiledWithN4WarmClass", "compiledWithN4Tid",
  "compiledWithN4Class", "compiledWithN4Hex", "compiledWithN4Len",
  "compiledWithN4Size", "compiledWithN4Delta", "compiledWithN4EofClass",
  "compiledWithN4EofDelta", "compiledWithN4EofAgainClass",
  "compiledWithN4EofAgainDelta",
  "compiledAsyncN1OwnerTid", "compiledAsyncN1WarmClass", "compiledAsyncN1Tid",
  "compiledAsyncN1Class", "compiledAsyncN1Hex", "compiledAsyncN1Len",
  "compiledAsyncN1Size", "compiledAsyncN1Delta", "compiledAsyncN1EofClass",
  "compiledAsyncN1EofDelta", "compiledAsyncN1EofAgainClass",
  "compiledAsyncN1EofAgainDelta",
  "compiledAsyncN4OwnerTid", "compiledAsyncN4WarmClass", "compiledAsyncN4Tid",
  "compiledAsyncN4Class", "compiledAsyncN4Hex", "compiledAsyncN4Len",
  "compiledAsyncN4Size", "compiledAsyncN4Delta", "compiledAsyncN4EofClass",
  "compiledAsyncN4EofDelta", "compiledAsyncN4EofAgainClass",
  "compiledAsyncN4EofAgainDelta",
  "compiledCtrlOwnerTid", "compiledCtrlWarmClass", "compiledCtrlClass",
  "compiledCtrlErrKind", "compiledCtrlDetailLen", "compiledCtrlDelta",
  "compiledCtrlTid", "compiledCtrlRetainClass", "compiledCtrlRetainHex",
  "compiledCtrlRetainLen", "compiledCtrlRetainSize", "compiledCtrlRetainDelta",
  "compiledFbOwnerTid", "compiledFbTid", "compiledFbClass", "compiledFbHex",
  "compiledFbLen", "compiledFbSize", "compiledFbDelta", "compiledFbFence",
  "lowerOwnerTid", "lowerWarmClass", "lowerStoredTid", "lowerStoredClass",
  "lowerStoredHex", "lowerStoredLen", "lowerStoredSize", "lowerStoredDelta",
  "lowerAliasedTid", "lowerAliasedClass", "lowerAliasedHex", "lowerAliasedLen",
  "lowerAliasedSize", "lowerAliasedDelta",
  "lowerAscribedTid", "lowerAscribedClass", "lowerAscribedHex",
  "lowerAscribedLen", "lowerAscribedSize", "lowerAscribedDelta",
  "lowerDiffPcTid", "lowerDiffPcClass", "lowerDiffPcHex", "lowerDiffPcLen",
  "lowerDiffPcSize", "lowerDiffPcDelta",
  "done"]

private def runOWN13 : IO UInt32 := do
  let rec ← Rec.new (own13Keys.map (fun k => (k, if k == "done" then "1" else "none")))

  -- Episode 1: eager recvOnDeliverRoute after a size-1 warm-up.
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
      let warm ← pinnedRouteRead pc 1
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "routeWarmClass" (routeShapeClass warm)
        pure ())
      let before1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r1 ← pinnedRouteRead pc 4
      let after1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeExactTid" (toString t)
        putRouteFull rec "routeExact" 4 r1
        Rec.put rec "routeExactDelta" (toString (after1 - before1))
        pure ())
      let before2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r2 ← pinnedRouteRead pc 64
      let after2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeShortTid" (toString t)
        putRouteFull rec "routeShort" 64 r2
        Rec.put rec "routeShortDelta" (toString (after2 - before2))
        pure ())
      let before3 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r3 ← pinnedRouteRead pc 64
      let after3 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "routeEofTid" (toString t)
        Rec.put rec "routeEofClass" (routeShapeClass r3)
        Rec.put rec "routeEofDelta" (toString (after3 - before3))
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 route: peer connect failed")
    checkWrite slot "ZOWN13-route" "OWN13 route"
    checkShutdown slot "OWN13 route"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode 2: eager recv? after a size-1 warm-up.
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
      let warm ← pinnedRecvQ pc 1
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "recvQWarmClass" (shapeClassOf warm)
        pure ())
      let before1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r1 ← pinnedRecvQ pc 4
      let after1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQData1Tid" (toString t)
        putRecvFull rec "recvQData1" 4 r1
        Rec.put rec "recvQData1Delta" (toString (after1 - before1))
        pure ())
      let before2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r2 ← pinnedRecvQ pc 64
      let after2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQData2Tid" (toString t)
        putRecvFull rec "recvQData2" 64 r2
        Rec.put rec "recvQData2Delta" (toString (after2 - before2))
        pure ())
      let before3 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r3 ← pinnedRecvQ pc 64
      let after3 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "recvQEofTid" (toString t)
        Rec.put rec "recvQEofClass" (shapeClassOf r3)
        Rec.put rec "recvQEofDelta" (toString (after3 - before3))
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 recv?: peer connect failed")
    checkWrite slot "QOWN13-recvq" "OWN13 recv?"
    checkShutdown slot "OWN13 recv?"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode 3: eager recvWithPinned default controls after a size-1 warm-up, repeated EOF.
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
      let warm ← pinnedRecvWith pc clock { size := 1, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "withPWarmClass" (shapeClassOf warm)
        pure ())
      let before1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r1 ← pinnedRecvWith pc clock { size := 4, deadline := none, stop := none }
      let after1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPData1Tid" (toString t)
        putRecvFull rec "withPData1" 4 r1
        Rec.put rec "withPData1Delta" (toString (after1 - before1))
        pure ())
      let before2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r2 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let after2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPData2Tid" (toString t)
        putRecvFull rec "withPData2" 64 r2
        Rec.put rec "withPData2Delta" (toString (after2 - before2))
        pure ())
      let before3 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r3 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let after3 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withPEofTid" (toString t)
        Rec.put rec "withPEofClass" (shapeClassOf r3)
        Rec.put rec "withPEofDelta" (toString (after3 - before3))
        pure ())
      let before4 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r4 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let after4 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        Rec.put rec "withPEofAgainClass" (shapeClassOf r4)
        Rec.put rec "withPEofAgainDelta" (toString (after4 - before4))
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 recvWithPinned: peer connect failed")
    checkWrite slot "POWN13-withp" "OWN13 recvWithPinned"
    checkShutdown slot "OWN13 recvWithPinned"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode 4: behavior-only recvWith? through PinnedConn.route.run.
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
        putRouteWithFull rec "withQData1" 4 r1
        pure ())
      let r2 ← runRouteWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withQData2Tid" (toString t)
        putRouteWithFull rec "withQData2" 64 r2
        pure ())
      let r3 ← runRouteWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "withQEofTid" (toString t)
        Rec.put rec "withQEofClass" (routeWithClass r3)
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 recvWith?: peer connect failed")
    checkWrite slot "withq" "OWN13 recvWith?"
    checkShutdown slot "OWN13 recvWith?"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode 5: behavior-only recvAsync through PinnedConn.route.run.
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
        putAsyncRouteFull rec "asyncData1" 4 r1
        pure ())
      let r2 ← runRouteAsync pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "asyncData2Tid" (toString t)
        putAsyncRouteFull rec "asyncData2" 64 r2
        pure ())
      let r3 ← runRouteAsync pc 64
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "asyncEofTid" (toString t)
        Rec.put rec "asyncEofClass" (asyncRouteClass r3)
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 recvAsync: peer connect failed")
    checkWrite slot "async-ok" "OWN13 recvAsync"
    checkShutdown slot "OWN13 recvAsync"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode 6: parked no-bytes fallback with owner-lane fence and positive delta.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let fbReady ← Event.new
    let fenceEv ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "fallbackOwnerTid" (toString t)
        Event.signal fbReady
        pure ())
      let before ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let after ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        putRecvFull rec "fallback" 64 r
        Rec.put rec "fallbackDelta" (toString (after - before))
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 fallback: peer connect failed")
    Event.wait fbReady
    match ← Sched.Executor.tryPushPinnedRaw e 0
        (LeanIn.Task.Item.ofAction (do
          Rec.put rec "fallbackFence" "1"
          Event.signal fenceEv)) with
    | .accepted => pure ()
    | .refused => throw (IO.userError "OWN13 fallback: fence push refused")
    Event.wait fenceEv
    checkWrite slot "OWN13-fallback" "OWN13 fallback"
    checkShutdown slot "OWN13 fallback"
    Event.wait done
    finishEpisode e route slot

  -- Episode 7: ready caller-stop fallback with buffered remainder, then eager retained bytes.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let gate ← Event.new
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "controlsOwnerTid" (toString t)
        Event.wait gate
        pure ())
      let _ ← pinnedRecvWith pc clock { size := 1, deadline := none, stop := none }
      let stop ← Runtime.PinnedConn.liftIO (α := LeanIn.Task.Task Unit) (do
        let cell ← LeanIn.Task.Join.new (α := Unit)
        let tok ← LeanIn.Task.Cancel.new
        pure (LeanIn.Task.Task.mk cell tok))
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        LeanIn.Task.Task.cancel stop (Runtime.sharedPush e) ()
        pure ())
      let before1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r1 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := some stop }
      let after1 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        recordNetErrorFields rec "controls" r1
        Rec.put rec "controlsDelta" (toString (after1 - before1))
        pure ())
      let before2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let r2 ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let after2 ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "controlsRetainTid" (toString t)
        putRecvFull rec "controlsRetain" 64 r2
        Rec.put rec "controlsRetainDelta" (toString (after2 - before2))
        Event.signal done
        pure ())
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 controls: peer connect failed")
    checkWrite slot "COWN13-keep" "OWN13 controls"
    checkShutdown slot "OWN13 controls"
    Event.signal gate
    Event.wait done
    finishEpisode e route slot

  -- Episode 8: explicit close then default receive, typed .io and positive delta.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let done ← Event.new
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "closedOwnerTid" (toString t)
        pure ())
      let before ← Runtime.PinnedConn.liftIO (α := Nat) (pinnedTakenSum e)
      let _ ← Runtime.PinnedConn.close pc
      let r ← pinnedRecvWith pc clock { size := 64, deadline := none, stop := none }
      let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
        let after ← pinnedTakenSum e
        recordNetErrorFields rec "closed" r
        Rec.put rec "closedDelta" (toString (after - before))
        Event.signal done
        resume (.value ()))
      pure ()
    let route ← startRoute e body
    let slot ← peerConnect route.port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "OWN13 closed: peer connect failed")
    Event.wait done
    finishEpisode e route slot

  -- Episode 9: foreign-lane refusal control.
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
    if slot == 0xffffffff then throw (IO.userError "OWN13 foreign: peer connect failed")
    Event.wait pcReady
    let some pc ← pcCell.atomically do pure (← get)
      | throw (IO.userError "OWN13 foreign: handler recorded no PinnedConn")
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
          recordNetErrorFields rec "foreign" r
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

  -- Compiled pinned-body episodes: carried recvWith? N=1/N=4, recvAsync N=1/N=4.
  runCompiledWithCase rec "compiledWithN1" 1 "wABCDEFGH"
  runCompiledWithCase rec "compiledWithN4" 4 "wABCDEFGHIJKLMNOPQRSTUVWXYZ012345"
  runCompiledAsyncCase rec "compiledAsyncN1" 1 "vabcdefgh"
  runCompiledAsyncCase rec "compiledAsyncN4" 4 "vabcdefghijklmnopqrstuvwxyz012345"
  -- Compiled controls-present ready-stop fallback and retained eager bytes.
  runCompiledCtrlCase rec "sCOWN13-c13keep"
  -- Compiled parked no-bytes fallback with owner-lane fence.
  runCompiledFbCase rec "OWN13-cwf"
  -- Stored/aliased/ascribed/different-pc compiled operand controls keep generic lowering.
  runLoweringCase rec "lSTORALIAASCRDIFF"

  emitRecord rec "OWN13" own13Keys
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN13"] => runOWN13
  | _ =>
      IO.eprintln "usage: OWN13"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
