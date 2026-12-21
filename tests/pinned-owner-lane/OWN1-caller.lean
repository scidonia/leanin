module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor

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

/-- Observed fields of one scenario, keyed by field name, flattened so a record stays one line. -/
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
        throw (IO.userError "OWN1: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 1
        (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "OWN1: route published no port")
  pure { port := port, task := task }

private def readMetric0 (e : Sched.Executor LeanIn.Task.Item 256) : IO (Option Nat) := do
  match ← Sched.Executor.metrics e with
  | some ms =>
      pure (match listAt? (ms.map (fun c => c.tid.toNat)) 0 with
        | some t => some t
        | none   => none)
  | none => pure none

private def requireSlot (port : UInt16) : IO UInt32 := do
  let slot ← peerConnect port.toUInt32
  if slot == 0xffffffff then
    throw (IO.userError "OWN1: loopback peer connect failed")
  pure slot

private def classifyLiftError (e : IO.Error) : String :=
  "err:" ++ errorKind e
    ++ ":closed:" ++ boolBit (LeanIn.Runtime.isConnClosed e)
    ++ ":matchesPinned:" ++ boolBit (errorText e == LeanIn.Runtime.pinnedClosedMessage)

private def recordRouteOutcome (rec : Rec) (outcome : Except IO.Error Unit) : IO Unit := do
  match outcome with
  | .ok () =>
      Rec.put rec "routeKind" "none"
      Rec.put rec "routeText" ""
  | .error e =>
      Rec.put rec "routeKind" (errorKind e)
      Rec.put rec "routeText" (errorText e)

private def finishRouteTask (route : Route) : IO (Except IO.Error Unit) := do
  let res ← IO.wait route.task
  match res with
  | .ok outcome => pure outcome
  | .error err => throw (IO.userError ("OWN1: route task failed: " ++ errorText err))

-- OWN1a: owner-lane value, synchronous bookkeeping, continuation and loopback reply.
private def runOWN1a : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let rec ← Rec.new [
    ("acceptedLoop", "none"), ("metric0Tid", "none"), ("ownerTid", "none"),
    ("liftTid", "none"), ("continuationTid", "none"), ("value", "none"),
    ("cellBefore", "none"), ("cellAfter", "none"), ("continuationCell", "none"),
    ("actRuns", "0"), ("sentHex", ""), ("sentLen", "0"),
    ("peerHex", ""), ("peerLen", "0"), ("peerEof", "0"), ("done", "1")]
  let cell ← Std.Mutex.new (0 : Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let acceptedLoop ← Runtime.PinnedConn.acceptedLoopId? pc
    let _ownerTid ← Runtime.PinnedConn.liftIO (do
      Rec.put rec "acceptedLoop" (optNatText acceptedLoop)
      let t ← tidNow
      Rec.put rec "ownerTid" (toString t)
      pure t)
    let value ← Runtime.PinnedConn.liftIO (do
      let before ← cell.atomically do pure (← get)
      Rec.put rec "cellBefore" (toString before)
      cell.atomically do set 1
      let after ← cell.atomically do pure (← get)
      Rec.put rec "cellAfter" (toString after)
      let _ ← bump rec "actRuns" 1
      let t ← tidNow
      Rec.put rec "liftTid" (toString t)
      let v := 7
      Rec.put rec "value" (toString v)
      pure v)
    let continuationCell ← Runtime.PinnedConn.liftIO (do
      let c ← cell.atomically do pure (← get)
      let t ← tidNow
      Rec.put rec "continuationCell" (toString c)
      Rec.put rec "continuationTid" (toString t)
      pure c)
    let reply ← Runtime.PinnedConn.liftIO (do
      let bytes := s!"OWN1a-v{value}-c{continuationCell}\n".toUTF8
      Rec.put rec "sentHex" (hexBytes bytes)
      Rec.put rec "sentLen" (toString bytes.size)
      pure bytes)
    let _ ← Runtime.PinnedConn.send pc reply
    pure ()
  let route ← startRoute e body
  let m0 ← readMetric0 e
  Rec.put rec "metric0Tid" (optNatText m0)
  let slot ← requireSlot route.port
  let peerHex ← peerReadAllHex slot 65536
  let eofBit ← peerLastEof slot
  Rec.put rec "peerHex" peerHex
  Rec.put rec "peerLen" (toString (peerHex.length / 2))
  Rec.put rec "peerEof" (toString eofBit.toNat)
  let _ ← peerClose slot
  Sched.Executor.stop e
  let _ ← finishRouteTask route
  emitRecord rec "OWN1a" [
    "acceptedLoop", "metric0Tid", "ownerTid", "liftTid", "continuationTid", "value",
    "cellBefore", "cellAfter", "continuationCell", "actRuns",
    "sentHex", "sentLen", "peerHex", "peerLen", "peerEof", "done"]
  pure 0

-- OWN1b: a lifted action's thrown IO.userError caught by Pinned.handle, handler continues and replies.
private def runOWN1b : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"), ("actRuns", "0"),
    ("caught", "0"), ("caughtKind", "none"), ("caughtText", ""),
    ("postLiftRuns", "0"), ("sentHex", ""), ("sentLen", "0"),
    ("peerHex", ""), ("peerLen", "0"), ("peerEof", "0"), ("done", "1")]
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (do
      let t ← tidNow
      Rec.put rec "ownerTid" (toString t)
      pure ())
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let _ ← bump rec "actRuns" 1
        throw (IO.userError "ol-lift-boom"))
      pure (.ok ())
    let outcome ← Runtime.Pinned.handle attempt (fun e => pure (.error e))
    let bytes ← Runtime.PinnedConn.liftIO (do
      let _ ← bump rec "postLiftRuns" 1
      let reply ← match outcome with
        | .ok () =>
            Rec.put rec "caught" "0"
            Rec.put rec "caughtKind" "none"
            Rec.put rec "caughtText" ""
            pure "OWN1b-not-caught\n"
        | .error e =>
            let kind := errorKind e
            Rec.put rec "caught" "1"
            Rec.put rec "caughtKind" kind
            Rec.put rec "caughtText" (errorText e)
            pure s!"OWN1b-caught-{kind}\n"
      let bytes := reply.toUTF8
      Rec.put rec "sentHex" (hexBytes bytes)
      Rec.put rec "sentLen" (toString bytes.size)
      pure bytes)
    let _ ← Runtime.PinnedConn.send pc bytes
    pure ()
  let route ← startRoute e body
  let m0 ← readMetric0 e
  Rec.put rec "metric0Tid" (optNatText m0)
  let slot ← requireSlot route.port
  let peerHex ← peerReadAllHex slot 65536
  let eofBit ← peerLastEof slot
  Rec.put rec "peerHex" peerHex
  Rec.put rec "peerLen" (toString (peerHex.length / 2))
  Rec.put rec "peerEof" (toString eofBit.toNat)
  let _ ← peerClose slot
  Sched.Executor.stop e
  let _ ← finishRouteTask route
  emitRecord rec "OWN1b" [
    "ownerTid", "metric0Tid", "actRuns", "caught", "caughtKind", "caughtText",
    "postLiftRuns", "sentHex", "sentLen", "peerHex", "peerLen", "peerEof", "done"]
  pure 0

-- OWN1c: explicit close refuses a later liftIO with Io.connClosedError; pre-close lift control.
private def runOWN1c : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"), ("preRuns", "0"), ("preValue", "none"),
    ("closed", "0"), ("postResult", "none"), ("postErrKind", "none"),
    ("postErrIsConnClosed", "0"), ("postErrText", ""), ("postActRuns", "0"), ("done", "1")]
  let doneEv ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _preValue ← Runtime.PinnedConn.liftIO (do
      let _ ← bump rec "preRuns" 1
      let t ← tidNow
      Rec.put rec "ownerTid" (toString t)
      let v := 33
      Rec.put rec "preValue" (toString v)
      pure v)
    let _ ← Runtime.PinnedConn.close pc
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let _ ← bump rec "postActRuns" 1
        pure ())
      pure (.ok ())
    let outcome ← Runtime.Pinned.handle attempt (fun e => pure (.error e))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      Rec.put rec "closed" "1"
      match outcome with
      | .ok () =>
          Rec.put rec "postResult" "value"
          Rec.put rec "postErrKind" "none"
          Rec.put rec "postErrIsConnClosed" "0"
          Rec.put rec "postErrText" ""
      | .error err =>
          Rec.put rec "postResult" "error"
          Rec.put rec "postErrKind" (errorKind err)
          Rec.put rec "postErrIsConnClosed" (boolBit (LeanIn.Runtime.isConnClosed err))
          Rec.put rec "postErrText" (errorText err)
      resume (.value ())
      Event.signal doneEv)
    pure ()
  let route ← startRoute e body
  let m0 ← readMetric0 e
  Rec.put rec "metric0Tid" (optNatText m0)
  let slot ← requireSlot route.port
  Event.wait doneEv
  let _ ← peerClose slot
  Sched.Executor.stop e
  let _ ← IO.wait route.task
  emitRecord rec "OWN1c" [
    "ownerTid", "metric0Tid", "preRuns", "preValue", "closed", "postResult",
    "postErrKind", "postErrIsConnClosed", "postErrText", "postActRuns", "done"]
  pure 0

-- OWN1d: connectionless Pinned.start and Pinned.startOn bodies lift IO and catch a thrown error.
private def runOWN1d : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let rec ← Rec.new [
    ("callerTid", "0"), ("worker1Tid", "0"),
    ("startSettlement", "none"), ("startLiftTid", "none"), ("startContTid", "none"),
    ("startValue", "none"), ("startCell", "none"), ("startActRuns", "0"),
    ("startThrowRuns", "0"), ("startCaughtKind", "none"), ("startCaughtText", ""),
    ("startOnSettlement", "none"), ("startOnLiftTid", "none"), ("startOnContTid", "none"),
    ("startOnValue", "none"), ("startOnCell", "none"), ("startOnActRuns", "0"),
    ("startOnThrowRuns", "0"), ("startOnCaughtKind", "none"), ("startOnCaughtText", ""),
    ("done", "1")]
  let startCell ← Std.Mutex.new (0 : Nat)
  let startOnCell ← Std.Mutex.new (0 : Nat)
  let startBody : Runtime.Pinned Unit := do
    let _ ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "startActRuns" 1
      startCell.atomically do set 1
      let t ← tidNow
      Rec.put rec "startLiftTid" (toString t)
      let v := 41
      Rec.put rec "startValue" (toString v)
      pure v)
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let _ ← bump rec "startThrowRuns" 1
        throw (IO.userError "ol-start-boom"))
      pure (.ok ())
    let outcome ← Runtime.Pinned.handle attempt (fun e => pure (.error e))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      match outcome with
      | .ok () =>
          Rec.put rec "startCaughtKind" "none"
          Rec.put rec "startCaughtText" ""
      | .error err =>
          Rec.put rec "startCaughtKind" (errorKind err)
          Rec.put rec "startCaughtText" (errorText err)
      let t ← tidNow
      Rec.put rec "startContTid" (toString t)
      let c ← startCell.atomically do pure (← get)
      Rec.put rec "startCell" (toString c)
      pure ())
    pure ()
  let startOnBody : Runtime.Pinned Unit := do
    let _ ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "startOnActRuns" 1
      startOnCell.atomically do set 1
      let t ← tidNow
      Rec.put rec "startOnLiftTid" (toString t)
      let v := 42
      Rec.put rec "startOnValue" (toString v)
      pure v)
    let attempt : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let _ ← bump rec "startOnThrowRuns" 1
        throw (IO.userError "ol-start-on-boom"))
      pure (.ok ())
    let outcome ← Runtime.Pinned.handle attempt (fun e => pure (.error e))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      match outcome with
      | .ok () =>
          Rec.put rec "startOnCaughtKind" "none"
          Rec.put rec "startOnCaughtText" ""
      | .error err =>
          Rec.put rec "startOnCaughtKind" (errorKind err)
          Rec.put rec "startOnCaughtText" (errorText err)
      let t ← tidNow
      Rec.put rec "startOnContTid" (toString t)
      let c ← startOnCell.atomically do pure (← get)
      Rec.put rec "startOnCell" (toString c)
      pure ())
    pure ()
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (Rec.put rec "callerTid" (toString ctid))
    let started ← Runtime.Pinned.start e startBody
    match started with
    | .error _ =>
        LeanIn.Task.Async.ofIO (Rec.put rec "startSettlement" "refused")
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO (Rec.put rec "startSettlement" (settleText s))
    let startedOn ← Runtime.Pinned.startOn e 1 startOnBody
    match startedOn with
    | .error _ =>
        LeanIn.Task.Async.ofIO (Rec.put rec "startOnSettlement" "refused")
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO (Rec.put rec "startOnSettlement" (settleText s))
    pure ()
  Runtime.runFresh e caller
  let tids ← Runtime.Carriers.tids carriers
  let worker1Tid := match listAt? (tids.map (fun t => t.toNat)) 0 with
    | some t => toString t
    | none   => "0"
  Rec.put rec "worker1Tid" worker1Tid
  try
    Runtime.Carriers.stop carriers
  finally
    Runtime.Carriers.join carriers
  emitRecord rec "OWN1d" [
    "callerTid", "worker1Tid",
    "startSettlement", "startLiftTid", "startContTid", "startValue", "startCell",
    "startActRuns", "startThrowRuns", "startCaughtKind", "startCaughtText",
    "startOnSettlement", "startOnLiftTid", "startOnContTid", "startOnValue", "startOnCell",
    "startOnActRuns", "startOnThrowRuns", "startOnCaughtKind", "startOnCaughtText", "done"]
  pure 0

-- OWN1e: routed executor stop inside a lifted action refuses the next liftIO with the pinned closed error.
private def runOWN1e : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"), ("preActRuns", "0"),
    ("stopActRuns", "0"), ("refusedActRuns", "0"),
    ("routeKind", "none"), ("routeText", ""), ("done", "1")]
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun _pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← bump rec "preActRuns" 1
      let t ← tidNow
      Rec.put rec "ownerTid" (toString t)
      pure ())
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← bump rec "stopActRuns" 1
      Sched.Executor.stop e
      pure ())
    let attempt : Runtime.Pinned String :=
      Runtime.PinnedConn.liftIO (α := String) (do
        let _ ← bump rec "refusedActRuns" 1
        pure "ran")
    let classification ← Runtime.Pinned.handle attempt (fun err => pure (classifyLiftError err))
    throw (IO.userError ("OL1E:" ++ classification))
  let route ← startRoute e body
  let m0 ← readMetric0 e
  Rec.put rec "metric0Tid" (optNatText m0)
  let slot ← requireSlot route.port
  let outcome ← finishRouteTask route
  let _ ← peerClose slot
  recordRouteOutcome rec outcome
  emitRecord rec "OWN1e" [
    "ownerTid", "metric0Tid", "preActRuns", "stopActRuns", "refusedActRuns",
    "routeKind", "routeText", "done"]
  pure 0

-- OWN1f: the route-live refusal precedes the explicit connection-close refusal when both hold.
private def runOWN1f : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"), ("closed", "0"),
    ("preActRuns", "0"), ("postActRuns", "0"),
    ("routeKind", "none"), ("routeText", ""), ("done", "1")]
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← bump rec "preActRuns" 1
      let t ← tidNow
      Rec.put rec "ownerTid" (toString t)
      pure ())
    let _ ← Runtime.PinnedConn.close pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      Rec.put rec "closed" "1"
      Sched.Executor.stop e
      resume (.value ()))
    let attempt : Runtime.Pinned String :=
      Runtime.PinnedConn.liftIO (α := String) (do
        let _ ← bump rec "postActRuns" 1
        pure "ran")
    let classification ← Runtime.Pinned.handle attempt (fun err => pure (classifyLiftError err))
    throw (IO.userError ("OL1F:" ++ classification))
  let route ← startRoute e body
  let m0 ← readMetric0 e
  Rec.put rec "metric0Tid" (optNatText m0)
  let slot ← requireSlot route.port
  let outcome ← finishRouteTask route
  let _ ← peerClose slot
  recordRouteOutcome rec outcome
  emitRecord rec "OWN1f" [
    "ownerTid", "metric0Tid", "closed", "preActRuns", "postActRuns",
    "routeKind", "routeText", "done"]
  pure 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["OWN1a"] => runOWN1a
  | ["OWN1b"] => runOWN1b
  | ["OWN1c"] => runOWN1c
  | ["OWN1d"] => runOWN1d
  | ["OWN1e"] => runOWN1e
  | ["OWN1f"] => runOWN1f
  | _ =>
      IO.eprintln "usage: OWN1a|OWN1b|OWN1c|OWN1d|OWN1e|OWN1f"
      pure 2

end PinnedOwnerLaneContract

public def main (args : List String) : IO UInt32 :=
  try
    PinnedOwnerLaneContract.main args
  catch err =>
    IO.eprintln s!"pinned-owner-lane-contract: setup failure: {err}"
    IO.Process.exit 2
