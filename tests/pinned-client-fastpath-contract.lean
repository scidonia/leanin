import LeanIn.Runtime.Net
import LeanIn.Net.Tcp
import LeanIn.Async
import Pfp3Provider

open LeanIn

/-!
# Pinned client fast-path contract caller

A downstream Lean caller built from `tests/pinned-client-fastpath-contract.lean` against the public tree
modules only. It drives:

- `Runtime.serveGroupCarriers` handlers over local loopback connections from the shell fixture's Python peer,
  `Runtime.Pinned.liftIO`, `Runtime.PinnedConn.liftIO`, `Runtime.Pinned.handle`, `Runtime.Pinned.bind`,
  `Runtime.Pinned.ret`, `Runtime.PinnedConn.close`, `Runtime.PinnedConn.awaitLeaf`, `Runtime.PinnedConn.send`,
  `Runtime.PinnedConn.recv`;
- connectionless `Runtime.Pinned.start`/`Pinned.startOn` bodies on a two-worker metered executor with
  `Runtime.startCarriersFrom`/`Runtime.runFresh`/`Runtime.Carriers.tids`;
- `Sched.Executor.stop`, `Sched.Executor.ownerToken`, `Sched.Executor.OwnerToken.same`;
- public `Pinned`/`OwnerToken` values crossing a separately compiled provider module (`Pfp3Provider`, written by
  the shell fixture);
- fixed loops of `Pinned.liftIO`/`PinnedConn.liftIO` and a `Pinned.ret`/`bind` positive detector control run in
  fresh processes under Valgrind callgrind by the shell fixture.

The caller prints one strict `record:pinnedFastpath|case=PFP3|arm=<arm>|...` line for a behavior arm, or one
`pinnedFastpathMeasure|n=...|mode=...|lifts=...|done=1` line for a measurement arm. The shell fixture owns every
assertion.
-/

namespace PinnedClientFastpathContract

private abbrev Exec := LeanIn.Sched.Executor LeanIn.Task.Item 256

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

private def metricTid (e : Exec) (i : Nat) : IO (Option Nat) := do
  match ← LeanIn.Sched.Executor.metrics e with
  | some ms =>
      pure (match listAt? (ms.map (fun c => c.tid.toNat)) i with
        | some t => some t
        | none   => none)
  | none => pure none

private def parseNat (s : String) : IO Nat := do
  match s.toNat? with
  | some n => pure n
  | none => throw (IO.userError s!"pinned-client-fastpath-contract: invalid count argument: {s}")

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

-- --- a one-line structured record store ----------------------------------------------------------

private structure Rec where
  m : Std.Mutex (List (String × String))

private def defaultVal (k : String) : String :=
  if k == "done" then "1"
  else if k.endsWith "Runs" || k.endsWith "Tid" || k.endsWith "Val" || k.endsWith "Len" ||
      k.endsWith "Size" || k.endsWith "Cell" || k.endsWith "Count" || k == "preVal" then "0"
  else "none"

private def Rec.new (keys : List String) : IO Rec := do
  let defaults := keys.map fun k => (k, defaultVal k)
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := (v.replace "|" "/").replace "\n" " "
  let value := if clean.isEmpty then "none" else clean
  r.m.atomically do
    set ((k, value) :: (← get).filter (fun kv => kv.1 != k))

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
    | some (_, v) => pure (match v.toNat? with | some x => x | none => 0)
    | none        => pure 0
  let next := cur + n
  Rec.put r k (toString next)
  pure next

private def emitRecord (rec : Rec) (arm : String) (keys : List String) : IO Unit := do
  let line ← Rec.rowLine rec s!"record:pinnedFastpath|case=PFP3|arm={arm}" keys
  IO.println line
  (← IO.getStdout).flush

private def recordRoute (rec : Rec) (outcome : Except IO.Error Unit) : IO Unit := do
  match outcome with
  | .ok () =>
      Rec.put rec "routeKind" "none"
      Rec.put rec "routeText" "none"
  | .error e =>
      Rec.put rec "routeKind" (errorKind e)
      Rec.put rec "routeText" (errorText e)

private def finishRouteTask (task : _root_.Task (Except IO.Error (Except IO.Error Unit))) :
    IO (Except IO.Error Unit) := do
  let res ← IO.wait task
  match res with
  | .ok outcome => pure outcome
  | .error err => pure (.error err)

private def startRouteTask (e : Exec) (portFile : String)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO (_root_.Task (Except IO.Error (Except IO.Error Unit))) := do
  let hooks ← Runtime.Hooks.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a => IO.FS.writeFile ⟨portFile⟩ (toString a.port ++ "\n")
    | .v6 _ => throw (IO.userError "PFP3: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce body
      return outcome) _root_.Task.Priority.dedicated
  pure task

-- --- behavior arms -------------------------------------------------------------------------------

private def liftKeys : List String :=
  ["routeKind", "routeText", "done", "ownerTid", "metricTid",
   "gVal", "gActRuns", "gTid", "gCaught", "gThrowRuns", "gCaughtKind", "gCaughtMsg",
   "gPostVal", "gPostRuns", "gPostTid",
   "cVal", "cActRuns", "cTid", "cCaught", "cThrowRuns", "cCaughtKind", "cCaughtMsg",
   "cPostVal", "cPostRuns", "cPostTid",
   "xmBuilt", "xmThroughLift", "xmCaught", "xmCross"]

private def runLiftArm (portFile : String) : IO UInt32 := do
  let rec ← Rec.new liftKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun _pc => do
    let tid ← Runtime.PinnedConn.liftIO (α := Nat) tidNow
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "ownerTid" (toString tid))
    let m0 ← Runtime.PinnedConn.liftIO (α := Option Nat) (metricTid e 0)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "metricTid" (optNatText m0))
    -- generic Pinned.liftIO: value + side effect once + continuation TID
    let gVal ← Runtime.Pinned.liftIO (α := Nat) (do
      let _ ← bump rec "gActRuns" 1
      let t ← tidNow
      Rec.put rec "gTid" (toString t)
      pure 7)
    let _ ← Runtime.Pinned.liftIO (α := Unit) (Rec.put rec "gVal" (toString gVal))
    let gCaught ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.liftIO (α := Unit) (do
          let _ ← bump rec "gThrowRuns" 1
          throw (IO.userError "pfp3-lift-boom"))
        pure ("not-caught" : String))
      (fun err => Runtime.Pinned.liftIO (α := String) (do
        Rec.put rec "gCaughtKind" (errorKind err)
        Rec.put rec "gCaughtMsg" (errorText err)
        pure "caught"))
    let _ ← Runtime.Pinned.liftIO (α := Unit) (Rec.put rec "gCaught" gCaught)
    let gPost ← Runtime.Pinned.liftIO (α := Nat) (do
      let _ ← bump rec "gPostRuns" 1
      let t ← tidNow
      Rec.put rec "gPostTid" (toString t)
      pure 11)
    let _ ← Runtime.Pinned.liftIO (α := Unit) (Rec.put rec "gPostVal" (toString gPost))
    -- PinnedConn.liftIO: the same controls
    let cVal ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "cActRuns" 1
      let t ← tidNow
      Rec.put rec "cTid" (toString t)
      pure 7)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "cVal" (toString cVal))
    let cCaught ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let _ ← bump rec "cThrowRuns" 1
          throw (IO.userError "pfp3-lift-boom"))
        pure ("not-caught" : String))
      (fun err => Runtime.PinnedConn.liftIO (α := String) (do
        Rec.put rec "cCaughtKind" (errorKind err)
        Rec.put rec "cCaughtMsg" (errorText err)
        pure "caught"))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "cCaught" cCaught)
    let cPost ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "cPostRuns" 1
      let t ← tidNow
      Rec.put rec "cPostTid" (toString t)
      pure 11)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "cPostVal" (toString cPost))
    -- public Pinned values crossing the external compiled provider module boundary
    let xmBuilt ← Pfp3Provider.built
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "xmBuilt" (toString xmBuilt))
    let xmThroughLift ← Pfp3Provider.throughLift 4
    let _ ← Runtime.PinnedConn.liftIO (α := Unit)
      (Rec.put rec "xmThroughLift" (toString xmThroughLift))
    let xmCaught ← Pfp3Provider.throughThrow (throw (IO.userError "pfp3-xm-boom"))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "xmCaught" (toString xmCaught))
    let callerP : Runtime.Pinned Nat := Runtime.Pinned.handle
      (Runtime.Pinned.bind (Runtime.Pinned.liftIO (α := Nat) (pure 20))
        (fun v => Runtime.Pinned.ret (v + 1)))
      (fun _ => Runtime.Pinned.ret 0)
    let xmCross ← Pfp3Provider.viaCaller callerP
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "xmCross" (toString xmCross))
    -- keep the pc parameter used so the handler is connection-backed
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (pure ())
    pure ()
  let task ← startRouteTask e portFile body
  let outcome ← finishRouteTask task
  recordRoute rec outcome
  emitRecord rec "lift" liftKeys
  pure 0

private def closeKeys : List String :=
  ["routeKind", "routeText", "done", "ownerTid", "metricTid",
   "preRuns", "preVal",
   "pcResult", "pcKind", "pcIsConnClosed", "pcMatchesConn", "pcMatchesPinned", "pcActRuns",
   "pnResult", "pnKind", "pnIsConnClosed", "pnMatchesConn", "pnMatchesPinned", "pnActRuns"]

private def recordLiftOutcome (rec : Rec) (pfx : String) (err : IO.Error) : IO Unit := do
  match err with
  | .userError msg => do
      Rec.put rec (pfx ++ "Result") "error"
      Rec.put rec (pfx ++ "Kind") "userError"
      Rec.put rec (pfx ++ "IsConnClosed") (boolBit (LeanIn.Runtime.isConnClosed (.userError msg)))
      Rec.put rec (pfx ++ "MatchesConn") (boolBit (msg == LeanIn.Runtime.connClosedMessage))
      Rec.put rec (pfx ++ "MatchesPinned") (boolBit (msg == LeanIn.Runtime.pinnedClosedMessage))
  | err => do
      Rec.put rec (pfx ++ "Result") "error"
      Rec.put rec (pfx ++ "Kind") "other"
      Rec.put rec (pfx ++ "IsConnClosed") (boolBit (LeanIn.Runtime.isConnClosed err))
      Rec.put rec (pfx ++ "MatchesConn") "0"
      Rec.put rec (pfx ++ "MatchesPinned") "0"

private def runCloseArm (portFile : String) : IO UInt32 := do
  let rec ← Rec.new closeKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← Runtime.PinnedConn.liftIO (α := Nat) tidNow
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "ownerTid" (toString tid))
    let m0 ← Runtime.PinnedConn.liftIO (α := Option Nat) (metricTid e 0)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "metricTid" (optNatText m0))
    let preVal ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "preRuns" 1
      pure 33)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "preVal" (toString preVal))
    let _ ← Runtime.PinnedConn.close pc
    let pcAttempt : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
        let _ ← bump rec "pcActRuns" 1
        pure ())
      pure (.ok ())
    let pnAttempt : Runtime.Pinned (Except IO.Error Unit) := do
      let _ ← Runtime.Pinned.liftIO (α := Unit) (do
        let _ ← bump rec "pnActRuns" 1
        pure ())
      pure (.ok ())
    let pcOut ← Runtime.Pinned.handle pcAttempt (fun err => pure (.error err))
    let pnOut ← Runtime.Pinned.handle pnAttempt (fun err => pure (.error err))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      match pcOut with
      | .ok () => Rec.put rec "pcResult" "value"
      | .error err => recordLiftOutcome rec "pc" err
      match pnOut with
      | .ok () => Rec.put rec "pnResult" "value"
      | .error err => recordLiftOutcome rec "pn" err
      resume (.value ()))
    pure ()
  let task ← startRouteTask e portFile body
  let outcome ← finishRouteTask task
  recordRoute rec outcome
  emitRecord rec "close" closeKeys
  pure 0

private def stopClosedKeys : List String :=
  ["routeKind", "routeText", "done", "ownerTid", "metricTid",
   "preRuns", "preVal", "closed", "pcActRuns", "pnActRuns"]

private def runStopClosedArm (portFile : String) : IO UInt32 := do
  let rec ← Rec.new stopClosedKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← Runtime.PinnedConn.liftIO (α := Nat) tidNow
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "ownerTid" (toString tid))
    let m0 ← Runtime.PinnedConn.liftIO (α := Option Nat) (metricTid e 0)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "metricTid" (optNatText m0))
    let preVal ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "preRuns" 1
      pure 7)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "preVal" (toString preVal))
    let _ ← Runtime.PinnedConn.close pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      Rec.put rec "closed" "1"
      LeanIn.Sched.Executor.stop e
      resume (.value ()))
    let pcOut ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let _ ← bump rec "pcActRuns" 1
          pure ())
        pure ("ok" : String))
      (fun err => pure (errorKind err ++ ":" ++ boolBit (LeanIn.Runtime.isConnClosed err) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.pinnedClosedMessage) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.connClosedMessage)))
    let pnOut ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.liftIO (α := Unit) (do
          let _ ← bump rec "pnActRuns" 1
          pure ())
        pure ("ok" : String))
      (fun err => pure (errorKind err ++ ":" ++ boolBit (LeanIn.Runtime.isConnClosed err) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.pinnedClosedMessage) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.connClosedMessage)))
    throw (IO.userError s!"pc={pcOut};pn={pnOut}")
  let task ← startRouteTask e portFile body
  let outcome ← finishRouteTask task
  recordRoute rec outcome
  emitRecord rec "stop-closed" stopClosedKeys
  pure 0

private def stopOpenKeys : List String :=
  ["routeKind", "routeText", "done", "ownerTid", "metricTid",
   "preRuns", "preVal", "stopped", "pcActRuns", "pnActRuns"]

private def runStopOpenArm (portFile : String) : IO UInt32 := do
  let rec ← Rec.new stopOpenKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← Runtime.PinnedConn.liftIO (α := Nat) tidNow
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "ownerTid" (toString tid))
    let m0 ← Runtime.PinnedConn.liftIO (α := Option Nat) (metricTid e 0)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "metricTid" (optNatText m0))
    let preVal ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "preRuns" 1
      pure 9)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "preVal" (toString preVal))
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      Rec.put rec "stopped" "1"
      LeanIn.Sched.Executor.stop e
      resume (.value ()))
    let pcOut ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let _ ← bump rec "pcActRuns" 1
          pure ())
        pure ("ok" : String))
      (fun err => pure (errorKind err ++ ":" ++ boolBit (LeanIn.Runtime.isConnClosed err) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.pinnedClosedMessage) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.connClosedMessage)))
    let pnOut ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.liftIO (α := Unit) (do
          let _ ← bump rec "pnActRuns" 1
          pure ())
        pure ("ok" : String))
      (fun err => pure (errorKind err ++ ":" ++ boolBit (LeanIn.Runtime.isConnClosed err) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.pinnedClosedMessage) ++ ":" ++
        boolBit (errorText err == LeanIn.Runtime.connClosedMessage)))
    throw (IO.userError s!"pc={pcOut};pn={pnOut}")
  let task ← startRouteTask e portFile body
  let outcome ← finishRouteTask task
  recordRoute rec outcome
  emitRecord rec "stop-open" stopOpenKeys
  pure 0

private def foreignKeys : List String :=
  ["routeKind", "routeText", "done", "ownerTid", "metric0Tid", "worker1Tid",
   "foreignSettlement", "foreignCallerTid", "foreignBodyTid",
   "foreignSendKind", "foreignSendMsg", "foreignSendMatch",
   "foreignRecvKind", "foreignRecvMsg", "foreignRecvMatch",
   "ownerRecvResult", "ownerRecvHex", "ownerRecvLen",
   "ownerSendResult", "ownerSendKind", "ownerSendMsg"]

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private partial def recvAtLeast (pc : Runtime.PinnedConn) (need : Nat) (acc : ByteArray)
    (fuel : Nat) : Runtime.Pinned (Except String ByteArray) := do
  if acc.size >= need then pure (.ok acc)
  else if fuel == 0 then pure (.error "recv-fuel")
  else
    let r ← Runtime.Pinned.handle
      (do
        let b ← Runtime.PinnedConn.recv pc 64
        pure (.ok b : Except IO.Error (Option ByteArray)))
      (fun e => pure (.error e))
    match r with
    | .error e => pure (.error (errorKind e ++ ":" ++ errorText e))
    | .ok none => pure (.error "eof")
    | .ok (some b) => recvAtLeast pc need (acc ++ b) (fuel - 1)

private def runForeignArm (portFile : String) : IO UInt32 := do
  let rec ← Rec.new foreignKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let pcReady ← Event.new
  let foreignDone ← Event.new
  let ownerBody : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let tid ← Runtime.PinnedConn.liftIO (α := Nat) tidNow
    let m0 ← Runtime.PinnedConn.liftIO (α := Option Nat) (metricTid e 0)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec "ownerTid" (toString tid)
      Rec.put rec "metric0Tid" (optNatText m0)
      pcCell.atomically do set (some pc)
      Event.signal pcReady
      pure ())
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Event.wait foreignDone)
    let recvOut ← recvAtLeast pc 9 ByteArray.empty 32
    match recvOut with
    | .ok bytes =>
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          Rec.put rec "ownerRecvResult" "ok"
          Rec.put rec "ownerRecvHex" (hexBytes bytes)
          Rec.put rec "ownerRecvLen" (toString bytes.size)
          pure ())
        pure ()
    | .error msg =>
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          Rec.put rec "ownerRecvResult" ("error:" ++ msg)
          Rec.put rec "ownerRecvHex" "none"
          Rec.put rec "ownerRecvLen" "0"
          pure ())
        pure ()
    let sendOut ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.send pc "owner-ok".toUTF8
        pure (.ok () : Except IO.Error Unit))
      (fun err => pure (.error err))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      match sendOut with
      | .ok () =>
          Rec.put rec "ownerSendResult" "ok"
          Rec.put rec "ownerSendKind" "none"
          Rec.put rec "ownerSendMsg" "none"
      | .error err =>
          Rec.put rec "ownerSendResult" "error"
          Rec.put rec "ownerSendKind" (errorKind err)
          Rec.put rec "ownerSendMsg" (errorText err)
      pure ())
    pure ()
  let task ← startRouteTask e portFile ownerBody
  Event.wait pcReady
  let some pc ← pcCell.atomically do pure (← get)
    | throw (IO.userError "PFP3: handler recorded no PinnedConn")
  let e2 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers2 ← Runtime.startCarriersFrom e2 1 1
  let foreignCaller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (Rec.put rec "foreignCallerTid" (toString ctid))
    let foreignBody : Runtime.Pinned Unit := do
      let _ ← Runtime.Pinned.liftIO (α := Unit) (do
        let t ← tidNow
        Rec.put rec "foreignBodyTid" (toString t)
        pure ())
      let sendOut ← Runtime.Pinned.handle
        (do
          let _ ← Runtime.PinnedConn.send pc "pfp3-forbidden".toUTF8
          pure (.ok () : Except IO.Error Unit))
        (fun err => pure (.error err))
      let recvOut ← Runtime.Pinned.handle
        (do
          let b ← Runtime.PinnedConn.recv pc 8
          pure (.ok b : Except IO.Error (Option ByteArray)))
        (fun err => pure (.error err))
      let _ ← Runtime.Pinned.liftIO (α := Unit) (do
        match sendOut with
        | .ok () =>
            Rec.put rec "foreignSendKind" "none"
            Rec.put rec "foreignSendMsg" "none"
            Rec.put rec "foreignSendMatch" "0"
        | .error err =>
            let m := errorText err
            Rec.put rec "foreignSendKind" (errorKind err)
            Rec.put rec "foreignSendMsg" m
            Rec.put rec "foreignSendMatch"
              (boolBit (m == LeanIn.Runtime.laneOwnerWrongWorkerMessage "PinnedConn.send" 1 0))
        match recvOut with
        | .ok _ =>
            Rec.put rec "foreignRecvKind" "none"
            Rec.put rec "foreignRecvMsg" "none"
            Rec.put rec "foreignRecvMatch" "0"
        | .error err =>
            let m := errorText err
            Rec.put rec "foreignRecvKind" (errorKind err)
            Rec.put rec "foreignRecvMsg" m
            Rec.put rec "foreignRecvMatch"
              (boolBit (m == LeanIn.Runtime.laneOwnerWrongWorkerMessage "PinnedConn.recv" 1 0))
        pure ())
      pure ()
    let started ← Runtime.Pinned.startOn e2 1 foreignBody
    match started with
    | .error _ =>
        LeanIn.Task.Async.ofIO (Rec.put rec "foreignSettlement" "refused")
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO (Rec.put rec "foreignSettlement" (settleText s))
    pure ()
  try
    Runtime.runFresh e2 foreignCaller
    -- The carrier records its thread id on its own thread before entering its shift and before the started
    -- body runs, so the foreign body's completion is the gate that makes the recorded id list nonempty.
    let worker1Tid ← do
      let tids ← Runtime.Carriers.tids carriers2
      match listAt? (tids.map (fun t => t.toNat)) 0 with
      | some t => pure (toString t)
      | none => throw (IO.userError "PFP3: worker 1 carrier recorded no tid")
    let _ ← Rec.put rec "worker1Tid" worker1Tid
    Event.signal foreignDone
    let outcome ← finishRouteTask task
    recordRoute rec outcome
    emitRecord rec "foreign" foreignKeys
    pure 0
  finally
    try
      Runtime.Carriers.stop carriers2
    finally
      Runtime.Carriers.join carriers2

private def connlessKeys : List String :=
  ["done", "callerTid", "worker1Tid",
   "startSettlement", "startLTid", "startLVal", "startLActRuns", "startLThrowRuns", "startLCaught",
   "startLCaughtKind", "startLCaughtMsg", "startLCell", "startLContTid",
   "startCTid", "startCVal", "startCActRuns", "startCThrowRuns", "startCCaught",
   "startCCaughtKind", "startCCaughtMsg", "startCCell", "startCContTid",
   "startOnSettlement", "startOnLTid", "startOnLVal", "startOnLActRuns", "startOnLThrowRuns",
   "startOnLCaught", "startOnLCaughtKind", "startOnLCaughtMsg", "startOnLCell", "startOnLContTid",
   "startOnCTid", "startOnCVal", "startOnCActRuns", "startOnCThrowRuns", "startOnCCaught",
   "startOnCCaughtKind", "startOnCCaughtMsg", "startOnCCell", "startOnCContTid",
   "tokSelf", "tokFresh", "xmTokSelf", "xmTokFresh"]

private def runConnlessArm : IO UInt32 := do
  let rec ← Rec.new connlessKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← Runtime.startCarriersFrom e 1 1
  let startCell ← Std.Mutex.new (0 : Nat)
  let startOnCell ← Std.Mutex.new (0 : Nat)
  let startBody : Runtime.Pinned Unit := do
    -- generic Pinned.liftIO
    let v ← Runtime.Pinned.liftIO (α := Nat) (do
      let _ ← bump rec "startLActRuns" 1
      startCell.atomically do set 1
      let t ← tidNow
      Rec.put rec "startLTid" (toString t)
      pure 41)
    let _ ← Runtime.Pinned.liftIO (α := Unit) (Rec.put rec "startLVal" (toString v))
    let caught ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.liftIO (α := Unit) (do
          let _ ← bump rec "startLThrowRuns" 1
          throw (IO.userError "pfp3-start-lift-boom"))
        pure ("not-caught" : String))
      (fun err => Runtime.Pinned.liftIO (α := String) (do
        Rec.put rec "startLCaughtKind" (errorKind err)
        Rec.put rec "startLCaughtMsg" (errorText err)
        pure "caught"))
    let _ ← Runtime.Pinned.liftIO (α := Unit) (do
      Rec.put rec "startLCaught" caught
      let t ← tidNow
      Rec.put rec "startLContTid" (toString t)
      let c ← startCell.atomically do pure (← get)
      Rec.put rec "startLCell" (toString c)
      pure ())
    -- PinnedConn.liftIO
    let cv ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "startCActRuns" 1
      let t ← tidNow
      Rec.put rec "startCTid" (toString t)
      pure 43)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "startCVal" (toString cv))
    let ccaught ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let _ ← bump rec "startCThrowRuns" 1
          throw (IO.userError "pfp3-start-conn-boom"))
        pure ("not-caught" : String))
      (fun err => Runtime.PinnedConn.liftIO (α := String) (do
        Rec.put rec "startCCaughtKind" (errorKind err)
        Rec.put rec "startCCaughtMsg" (errorText err)
        pure "caught"))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec "startCCaught" ccaught
      let t ← tidNow
      Rec.put rec "startCContTid" (toString t)
      let c ← startCell.atomically do pure (← get)
      Rec.put rec "startCCell" (toString c)
      pure ())
    pure ()
  let startOnBody : Runtime.Pinned Unit := do
    let v ← Runtime.Pinned.liftIO (α := Nat) (do
      let _ ← bump rec "startOnLActRuns" 1
      startOnCell.atomically do set 1
      let t ← tidNow
      Rec.put rec "startOnLTid" (toString t)
      pure 42)
    let _ ← Runtime.Pinned.liftIO (α := Unit) (Rec.put rec "startOnLVal" (toString v))
    let caught ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.Pinned.liftIO (α := Unit) (do
          let _ ← bump rec "startOnLThrowRuns" 1
          throw (IO.userError "pfp3-start-on-lift-boom"))
        pure ("not-caught" : String))
      (fun err => Runtime.Pinned.liftIO (α := String) (do
        Rec.put rec "startOnLCaughtKind" (errorKind err)
        Rec.put rec "startOnLCaughtMsg" (errorText err)
        pure "caught"))
    let _ ← Runtime.Pinned.liftIO (α := Unit) (do
      Rec.put rec "startOnLCaught" caught
      let t ← tidNow
      Rec.put rec "startOnLContTid" (toString t)
      let c ← startOnCell.atomically do pure (← get)
      Rec.put rec "startOnLCell" (toString c)
      pure ())
    let cv ← Runtime.PinnedConn.liftIO (α := Nat) (do
      let _ ← bump rec "startOnCActRuns" 1
      let t ← tidNow
      Rec.put rec "startOnCTid" (toString t)
      pure 44)
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (Rec.put rec "startOnCVal" (toString cv))
    let ccaught ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
          let _ ← bump rec "startOnCThrowRuns" 1
          throw (IO.userError "pfp3-start-on-conn-boom"))
        pure ("not-caught" : String))
      (fun err => Runtime.PinnedConn.liftIO (α := String) (do
        Rec.put rec "startOnCCaughtKind" (errorKind err)
        Rec.put rec "startOnCCaughtMsg" (errorText err)
        pure "caught"))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      Rec.put rec "startOnCCaught" ccaught
      let t ← tidNow
      Rec.put rec "startOnCContTid" (toString t)
      let c ← startOnCell.atomically do pure (← get)
      Rec.put rec "startOnCCell" (toString c)
      pure ())
    pure ()
  let caller : LeanIn.Task.Async Unit := do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    LeanIn.Task.Async.ofIO (Rec.put rec "callerTid" (toString ctid))
    let started ← Runtime.Pinned.start e startBody
    match started with
    | .error _ => LeanIn.Task.Async.ofIO (Rec.put rec "startSettlement" "refused")
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        LeanIn.Task.Async.ofIO (Rec.put rec "startSettlement" (settleText s))
    let startedOn ← Runtime.Pinned.startOn e 1 startOnBody
    match startedOn with
    | .error _ => LeanIn.Task.Async.ofIO (Rec.put rec "startOnSettlement" "refused")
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
  -- OwnerToken identity across public tokens and across the compiled provider module boundary.
  let eA ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let eB ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let ta1 := LeanIn.Sched.Executor.ownerToken eA
  let ta2 := LeanIn.Sched.Executor.ownerToken eA
  let tb := LeanIn.Sched.Executor.ownerToken eB
  Rec.put rec "tokSelf" (boolBit (LeanIn.Sched.Executor.OwnerToken.same ta1 ta2))
  Rec.put rec "tokFresh" (boolBit (LeanIn.Sched.Executor.OwnerToken.same ta1 tb))
  Rec.put rec "xmTokSelf" (boolBit (Pfp3Provider.tokenSame ta1 ta2))
  Rec.put rec "xmTokFresh" (boolBit (Pfp3Provider.tokenSame ta1 tb))
  emitRecord rec "connless" connlessKeys
  pure 0

-- --- fixed measurement loops and positive detector control --------------------------------------

private partial def liftLoopGeneric (n : Nat) : Runtime.Pinned Unit :=
  if n == 0 then pure ()
  else do
    let _ ← Runtime.Pinned.liftIO (α := Unit) (pure ())
    liftLoopGeneric (n - 1)

private partial def liftLoopConn (n : Nat) : Runtime.Pinned Unit :=
  if n == 0 then pure ()
  else do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (pure ())
    liftLoopConn (n - 1)

private partial def connLiftLoopGeneric (n : Nat) : Runtime.Pinned Unit :=
  if n == 0 then pure ()
  else do
    let _ ← Runtime.Pinned.liftIO (α := Unit) (pure ())
    connLiftLoopGeneric (n - 1)

private partial def connLiftLoopConn (n : Nat) : Runtime.Pinned Unit :=
  if n == 0 then pure ()
  else do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (pure ())
    connLiftLoopConn (n - 1)

private partial def retBindLoop (n : Nat) : Runtime.Pinned Unit :=
  if n == 0 then Runtime.Pinned.ret ()
  else Runtime.Pinned.bind (Runtime.Pinned.ret (n : Nat)) (fun _ => retBindLoop (n - 1))

private def emitMeasure (n : Nat) (mode : String) : IO Unit := do
  IO.println s!"pinnedFastpathMeasure|n={n}|mode={mode}|lifts={n}|done=1"
  (← IO.getStdout).flush

private def runConnlessMeasure (mode : String) (n : Nat) : IO UInt32 := do
  let body : Runtime.Pinned Unit ←
    match mode with
    | "lift-connless-generic" => pure (liftLoopGeneric n)
    | "lift-connless-conn" => pure (liftLoopConn n)
    | "control-retbind" => pure (retBindLoop n)
    | _ => throw (IO.userError s!"PFP3: unknown connectionless measurement mode: {mode}")
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let okCell ← Std.Mutex.new false
  let caller : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e body
    match started with
    | .error _ =>
        LeanIn.Task.Async.ofIO (throw (IO.userError s!"PFP3: measurement start refused: {mode}"))
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        match s with
        | .completed _ =>
            LeanIn.Task.Async.ofIO (okCell.atomically do set true)
        | _ =>
            LeanIn.Task.Async.ofIO (throw (IO.userError s!"PFP3: measurement did not complete: {mode}"))
    pure ()
  Runtime.runFresh e caller
  let ok ← okCell.atomically do pure (← get)
  if !ok then throw (IO.userError s!"PFP3: measurement did not settle: {mode}")
  emitMeasure n mode
  pure 0

private def runConnMeasure (mode : String) (n : Nat) (portFile : String) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun _pc =>
    match mode with
    | "lift-conn-generic" => connLiftLoopGeneric n
    | "lift-conn-conn" => connLiftLoopConn n
    | _ => Runtime.Pinned.fail (IO.userError s!"PFP3: unknown connection measurement mode: {mode}")
  let task ← startRouteTask e portFile body
  let outcome ← finishRouteTask task
  match outcome with
  | .ok () => pure ()
  | .error err =>
      throw (IO.userError s!"PFP3: measurement route failed: {errorKind err}:{errorText err}")
  emitMeasure n mode
  pure 0

private def emitRecordCase (rec : Rec) (caseId arm : String) (keys : List String) : IO Unit := do
  let line ← Rec.rowLine rec s!"record:pinnedFastpath|case={caseId}|arm={arm}" keys
  IO.println line
  (← IO.getStdout).flush

private def netWord : LeanIn.Net.Error → String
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
  | _          => "none"

private def netText : LeanIn.Net.Error → String :=
  fun e => match e with
    | .connect m => "connect:" ++ m
    | .dns m     => "dns:" ++ m
    | .deadline  => "deadline"
    | .cancelled => "cancelled"
    | .busy      => "busy"
    | .closed    => "closed"
    | .io m      => "io:" ++ m

private def exceptWord {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _    => "ok"
  | .error e => netWord e

private def exceptDetail {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _    => "none"
  | .error e => netText e

private def sameIoError {α β : Type} (r1 : Except LeanIn.Net.Error α)
    (r2 : Except LeanIn.Net.Error β) : Bool :=
  match r1, r2 with
  | .error e1, .error e2 => netWord e1 == "io" && netWord e2 == "io"
  | _, _ => false

private def sameErrorKind {α β : Type} (r1 : Except LeanIn.Net.Error α)
    (r2 : Except LeanIn.Net.Error β) : Bool :=
  match r1, r2 with
  | .error e1, .error e2 => netWord e1 == netWord e2
  | _, _ => false

private def finishWord : Except (LeanIn.Net.FinishError LeanIn.Net.Error) Unit → String
  | .ok () => "ok"
  | .error .unsupported => "unsupported"
  | .error (.stream e)  => "stream:" ++ netWord e
  | .error .noProgress  => "noProgress"
  | .error .closed      => "closed"
  | .error .busy        => "busy"

private def finishDetail : Except (LeanIn.Net.FinishError LeanIn.Net.Error) Unit → String
  | .ok () => "none"
  | .error .unsupported => "unsupported"
  | .error (.stream e)  => "stream:" ++ netText e
  | .error .noProgress  => "noProgress"
  | .error .closed      => "closed"
  | .error .busy        => "busy"

private def parsePort (s : String) : IO UInt16 := do
  match s.toNat? with
  | some n => pure n.toUInt16
  | none   => throw (IO.userError s!"pinned-client-fastpath-contract: invalid port argument: {s}")

private def parseNatArg (s : String) : IO Nat := parseNat s

private def asyncIO {α : Type} (act : IO α) : LeanIn.Task.Async α :=
  LeanIn.Task.Async.ofIO act

private def failAsync (msg : String) : LeanIn.Task.Async Unit :=
  LeanIn.Task.Async.ofIO (throw (IO.userError msg))

private def runOwnerAsync {α : Type} (e : Exec) (prog : LeanIn.Task.Async α) : IO α :=
  LeanIn.Runtime.withCarrierLoop fun lp => LeanIn.Runtime.runOn lp e prog

private def runFreshPinned (e : Exec) (body : Runtime.Pinned Unit) : IO Unit := do
  let caller : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e body
    match started with
    | .error _ =>
        LeanIn.Task.Async.ofIO
          (throw (IO.userError "PFP: pinned start refused"))
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        match s with
        | .completed _ => pure ()
        | _ =>
            LeanIn.Task.Async.ofIO
              (throw (IO.userError s!"PFP: pinned body did not complete: {settleText s}"))
  Runtime.runFresh e caller

private partial def pfp1SendLoop (mode : String) (pc : LeanIn.Net.Tcp.PinnedClient) (n : Nat) :
    Runtime.Pinned (Except LeanIn.Net.Error Unit) :=
  if n == 0 then pure (.ok ())
  else do
    let r ← match mode with
      | "send-full" =>
          Runtime.Pinned.awaitTask (LeanIn.Net.Tcp.PinnedClient.send pc "x".toUTF8)
      | "sendall-full" =>
          Runtime.Pinned.awaitTask (LeanIn.Net.Tcp.PinnedClient.sendAll pc #["x".toUTF8])
      | _ => pure (.error (.io s!"unknown PFP1 measurement mode: {mode}"))
    match r with
    | .error e => pure (.error e)
    | .ok () => pfp1SendLoop mode pc (n - 1)

private def runPfp1Measure (mode : String) (n : Nat) (port : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.Pinned Unit := do
    match ← Runtime.Pinned.awaitTask
        (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port)) with
    | .error err => throw (IO.userError s!"PFP1 measure connect: {netText err}")
    | .ok pc =>
        match ← pfp1SendLoop mode pc n with
        | .error err => throw (IO.userError s!"PFP1 measure send: {netText err}")
        | .ok () =>
            match ← Runtime.Pinned.awaitTask (LeanIn.Net.Tcp.PinnedClient.close pc) with
            | .ok () => pure ()
            | .error err => throw (IO.userError s!"PFP1 measure close: {netText err}")
  runFreshPinned e body
  emitMeasure n mode
  pure 0

private partial def pfp2AsyncRecvNone (pc : LeanIn.Net.Tcp.PinnedClient) (n : Nat) :
    LeanIn.Task.Async (Except LeanIn.Net.Error Unit) :=
  if n == 0 then pure (.ok ())
  else do
    match ← LeanIn.Net.Tcp.PinnedClient.recv pc 65536 with
    | .ok none => pfp2AsyncRecvNone pc (n - 1)
    | .ok (some _) => pure (.error (.io "PFP2 measure: unexpected data in recv-eof"))
    | .error e => pure (.error e)

private partial def pfp2AsyncRecvOne (pc : LeanIn.Net.Tcp.PinnedClient) (n : Nat) :
    LeanIn.Task.Async (Except LeanIn.Net.Error Unit) :=
  if n == 0 then pure (.ok ())
  else do
    match ← LeanIn.Net.Tcp.PinnedClient.recv pc 1 with
    | .ok none => pure (.error (.io "PFP2 measure: unexpected eof in recv-suffix"))
    | .ok (some b) =>
        if b.size == 1 then pfp2AsyncRecvOne pc (n - 1)
        else pure (.error (.io s!"PFP2 measure: recv-suffix byte length {b.size}"))
    | .error e => pure (.error e)

private def runPfp2Measure (mode : String) (n : Nat) (port : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 measure connect: {netText err}"
    | .ok pc =>
        match mode with
        | "recv-eof" =>
            match ← LeanIn.Net.Tcp.PinnedClient.recv pc 65536 with
            | .ok none => pure ()
            | .ok (some _) => failAsync "PFP2 measure recv-eof: warm-up returned data"
            | .error err => failAsync s!"PFP2 measure recv-eof warm-up: {netText err}"
            match ← pfp2AsyncRecvNone pc n with
            | .ok () => pure ()
            | .error err => failAsync s!"PFP2 measure recv-eof loop: {netText err}"
        | "recv-suffix" =>
            let hooks ← asyncIO LeanIn.Runtime.Hooks.new
            let hc ← asyncIO LeanIn.Runtime.HarnessClock.new
            let clock := LeanIn.Runtime.HarnessClock.clock hc
            let j ← asyncIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
            let c ← asyncIO LeanIn.Task.Cancel.new
            let _ ← asyncIO (LeanIn.Task.Join.resolveFirst j (LeanIn.Runtime.sharedPush e) ())
            let stop : LeanIn.Task.Task Unit := ⟨j, c⟩
            match ← LeanIn.Net.Tcp.PinnedClient.recv? pc hooks clock stop none with
            | .ok none => pure ()
            | .ok (some _) => failAsync "PFP2 measure recv-suffix: controlled warm-up took data"
            | .error err => failAsync s!"PFP2 measure recv-suffix controlled warm-up: {netText err}"
            match ← LeanIn.Net.Tcp.PinnedClient.recv pc 1 with
            | .ok none => failAsync "PFP2 measure recv-suffix: warm-up recv saw eof"
            | .ok (some b) =>
                if b.size == 1 then pure ()
                else failAsync s!"PFP2 measure recv-suffix warm-up length {b.size}"
            | .error err => failAsync s!"PFP2 measure recv-suffix warm-up recv: {netText err}"
            match ← pfp2AsyncRecvOne pc n with
            | .ok () => pure ()
            | .error err => failAsync s!"PFP2 measure recv-suffix loop: {netText err}"
        | "recv-wait" =>
            if n > 0 then
              match ← LeanIn.Net.Tcp.PinnedClient.recv pc 1 with
              | .ok (some b) =>
                  if b.size == 1 then pure ()
                  else failAsync s!"PFP2 measure recv-wait length {b.size}"
              | .ok none => failAsync "PFP2 measure recv-wait saw eof"
              | .error err => failAsync s!"PFP2 measure recv-wait: {netText err}"
            else pure ()
        | _ => failAsync s!"PFP2 measure: unknown mode {mode}"
        match ← LeanIn.Net.Tcp.PinnedClient.close pc with
        | .ok () => pure ()
        | .error err => failAsync s!"PFP2 measure close: {netText err}"
  emitMeasure n mode
  pure 0

private partial def pfp4PureGatesLoop (pc : LeanIn.Net.Tcp.PinnedClient)
    (source : LeanIn.Net.Tcp.PinnedBodySource) (n : Nat) :
    Runtime.Pinned (Except LeanIn.Net.Error Unit) :=
  if n == 0 then pure (.ok ())
  else do
    match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
    | .error e => pure (.error e)
    | .ok s =>
      match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
      | .error e => pure (.error e)
      | .ok h =>
        match ← LeanIn.Net.Tcp.StreamHandle.requestBody h with
        | .error e => pure (.error e)
        | .ok req =>
          match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
          | .error e => pure (.error e)
          | .ok resp =>
            match ← resp.close with
            | .error e => pure (.error e)
            | .ok () =>
              match ← req.close with
              | .error e => pure (.error e)
              | .ok () => pfp4PureGatesLoop pc source (n - 1)

private def runPfp4Measure (n : Nat) (port : UInt16) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let source : LeanIn.Net.Tcp.PinnedBodySource := {
    next := Runtime.Pinned.ret (.ok (none : Option ByteArray))
    close := Runtime.Pinned.ret (.ok ())
  }
  let body : Runtime.Pinned Unit := do
    match ← Runtime.Pinned.awaitTask
        (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port)) with
    | .error err => throw (IO.userError s!"PFP4 measure connect: {netText err}")
    | .ok pc =>
        match ← pfp4PureGatesLoop pc source n with
        | .error err => throw (IO.userError s!"PFP4 measure gates: {netText err}")
        | .ok () =>
            match ← Runtime.Pinned.awaitTask (LeanIn.Net.Tcp.PinnedClient.close pc) with
            | .ok () => pure ()
            | .error err => throw (IO.userError s!"PFP4 measure close: {netText err}")
  runFreshPinned e body
  emitMeasure n "pure-gates"
  pure 0

private def netOutcome {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _ => "ok"
  | .error e => "error:" ++ netText e

private def hexField (b : ByteArray) : String :=
  if b.isEmpty then "-" else hexBytes b

private def recvWord : Except LeanIn.Net.Error (Option ByteArray) → String
  | .ok none => "ok:none"
  | .ok (some b) => "ok:some:" ++ hexField b
  | .error e => "error:" ++ netText e

private def optOptWord : Except LeanIn.Net.Error (Option (Option ByteArray)) → String
  | .ok none => "none"
  | .ok (some none) => "some:none"
  | .ok (some (some b)) => "some:some:" ++ hexField b
  | .error e => "error:" ++ netText e

private def recvUntilWord :
    Except LeanIn.Net.Error (Option (Option LeanIn.Net.RecvUntilResult)) → String
  | .ok none => "none"
  | .ok (some none) => "some:none"
  | .ok (some (some (.found b))) => "found:" ++ hexField b
  | .ok (some (some .capped)) => "capped"
  | .ok (some (some (.eof b))) => "eof:" ++ hexField b
  | .error e => "error:" ++ netText e

private def finishOutcome {α : Type} : Except (LeanIn.Net.FinishError LeanIn.Net.Error) α → String
  | .ok _ => "ok"
  | .error e => "error:" ++ (match e with
    | .unsupported => "unsupported"
    | .stream ne => "stream:" ++ netText ne
    | .noProgress => "noProgress"
    | .closed => "closed"
    | .busy => "busy")

private def writeFifo (path text : String) : IO Unit :=
  IO.FS.withFile path .write fun h => h.putStrLn text

private def signalChannel {α : Type} (e : Exec) (ch : LeanIn.Task.Sync.Channel α) (v : α) :
    Runtime.Pinned Unit := do
  let _ ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.trySend ch v (LeanIn.Runtime.sharedPush e))
  pure ()

private def recvChannelP {α : Type} (ch : LeanIn.Task.Sync.Channel α) :
    Runtime.Pinned (LeanIn.Task.Sync.RecvResult α) :=
  Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.recv ch)

private def pfp1SendEagerKeys : List String :=
  ["done", "connect", "send1", "sendAll1", "sendEmpty", "sendAllEmpty", "sendAllMixed", "close"]

private def runPfp1SendEager (port : UInt16) : IO UInt32 := do
  let rec ← Rec.new pfp1SendEagerKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-eager connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect" "ok")
        let r1 ← LeanIn.Net.Tcp.PinnedClient.send pc "pfp1-alpha".toUTF8
        asyncIO (Rec.put rec "send1" (netOutcome r1))
        let r2 ← LeanIn.Net.Tcp.PinnedClient.sendAll pc #["pfp1-".toUTF8, "beta".toUTF8]
        asyncIO (Rec.put rec "sendAll1" (netOutcome r2))
        let r3 ← LeanIn.Net.Tcp.PinnedClient.send pc ByteArray.empty
        asyncIO (Rec.put rec "sendEmpty" (netOutcome r3))
        let r4 ← LeanIn.Net.Tcp.PinnedClient.sendAll pc #[]
        asyncIO (Rec.put rec "sendAllEmpty" (netOutcome r4))
        let r5 ← LeanIn.Net.Tcp.PinnedClient.sendAll pc
          #[ByteArray.empty, "pfp1-".toUTF8, ByteArray.empty, "x".toUTF8]
        asyncIO (Rec.put rec "sendAllMixed" (netOutcome r5))
        let rc ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "close" (netOutcome rc))
  emitRecordCase rec "PFP1" "send-eager" pfp1SendEagerKeys
  pure 0

private def pfp1SendPartialKeys : List String :=
  ["done", "connect", "entered", "finishedBefore", "busySend", "firstSendAll", "afterSend", "close"]

private def runPfp1SendPartial (port : UInt16) (gatePath : String) : IO UInt32 := do
  let rec ← Rec.new pfp1SendPartialKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-partial connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect" "ok")
        let entered ← asyncIO (LeanIn.Task.Sync.Channel.new Unit 1)
        let doneRef ← asyncIO (Std.Mutex.new false)
        let chunk : ByteArray := ByteArray.mk (Array.replicate (1024 * 1024) (0x5A : UInt8))
        let chunks : Array ByteArray := Array.replicate 16 chunk
        let h ← LeanIn.Task.Async.spawn (do
          let _ ← LeanIn.Task.Sync.Channel.send entered ()
          let r ← LeanIn.Net.Tcp.PinnedClient.sendAll pc chunks
          asyncIO (Rec.put rec "firstSendAll" (netOutcome r))
          asyncIO (doneRef.atomically do set true)
          pure r)
        let er ← LeanIn.Task.Sync.Channel.recv entered
        let enterText := match er with
          | .value _ => "1"
          | .empty => "empty"
          | .closed => "closed"
        asyncIO (Rec.put rec "entered" enterText)
        let before ← asyncIO (doneRef.atomically do pure (← get))
        asyncIO (Rec.put rec "finishedBefore" (if before then "1" else "0"))
        let busy ← LeanIn.Net.Tcp.PinnedClient.send pc "busy-probe".toUTF8
        asyncIO (Rec.put rec "busySend" (netOutcome busy))
        asyncIO (writeFifo gatePath "go")
        let firstR ← LeanIn.Task.Async.await h
        asyncIO (Rec.put rec "firstSendAll" (netOutcome firstR))
        let after ← LeanIn.Net.Tcp.PinnedClient.send pc "after-partial".toUTF8
        asyncIO (Rec.put rec "afterSend" (netOutcome after))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "close" (netOutcome cl))
  emitRecordCase rec "PFP1" "send-partial" pfp1SendPartialKeys
  pure 0

private def pfp1SendControlsKeys : List String :=
  ["done", "connect1", "busyEntered", "busyFinishedBefore", "busySend", "firstBusyWrite",
   "close1", "connect2", "close2", "duringClose", "afterRelease", "connect3", "releasedClose",
   "releasedSend", "releasedSendAll", "connect4", "finish1", "finish2", "writeShutSend",
   "writeShutSendAll", "recvAfterFinish", "close4", "connect5", "resetAck", "resetSend1",
   "resetSend2", "resetSame", "connect6", "controlSend", "controlClose"]

private def runPfp1SendControls (port : UInt16) (gatePath ackPath : String) : IO UInt32 := do
  let rec ← Rec.new pfp1SendControlsKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    -- Connection 1: a parked write refuses a second send as .busy, then the parked write succeeds.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-controls connect1: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect1" "ok")
        let entered ← asyncIO (LeanIn.Task.Sync.Channel.new Unit 1)
        let doneRef ← asyncIO (Std.Mutex.new false)
        let chunk : ByteArray := ByteArray.mk (Array.replicate (1024 * 1024) (0x5A : UInt8))
        let chunks : Array ByteArray := Array.replicate 16 chunk
        let h ← LeanIn.Task.Async.spawn (do
          let _ ← LeanIn.Task.Sync.Channel.send entered ()
          let r ← LeanIn.Net.Tcp.PinnedClient.sendAll pc chunks
          asyncIO (Rec.put rec "firstBusyWrite" (netOutcome r))
          asyncIO (doneRef.atomically do set true)
          pure r)
        let er ← LeanIn.Task.Sync.Channel.recv entered
        let enterText := match er with
          | .value _ => "1"
          | .empty => "empty"
          | .closed => "closed"
        asyncIO (Rec.put rec "busyEntered" enterText)
        let before ← asyncIO (doneRef.atomically do pure (← get))
        asyncIO (Rec.put rec "busyFinishedBefore" (if before then "1" else "0"))
        let busy ← LeanIn.Net.Tcp.PinnedClient.send pc "busy-probe".toUTF8
        asyncIO (Rec.put rec "busySend" (netOutcome busy))
        asyncIO (writeFifo gatePath "go")
        let firstR ← LeanIn.Task.Async.await h
        asyncIO (Rec.put rec "firstBusyWrite" (netOutcome firstR))
        let cl1 ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "close1" (netOutcome cl1))
    -- Connection 2: close leads, a queued send sees .busy, a later send sees .closed.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-controls connect2: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect2" "ok")
        let hs ← LeanIn.Task.Async.spawn (LeanIn.Net.Tcp.PinnedClient.send pc "during".toUTF8)
        let hc ← LeanIn.Task.Async.spawn (LeanIn.Net.Tcp.PinnedClient.close pc)
        let rc ← LeanIn.Task.Async.await hc
        let rs ← LeanIn.Task.Async.await hs
        asyncIO (Rec.put rec "close2" (netOutcome rc))
        asyncIO (Rec.put rec "duringClose" (netOutcome rs))
        let after ← LeanIn.Net.Tcp.PinnedClient.send pc "after".toUTF8
        asyncIO (Rec.put rec "afterRelease" (netOutcome after))
    -- Connection 3: a released handle refuses send and sendAll as .closed with no peer bytes.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-controls connect3: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect3" "ok")
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "releasedClose" (netOutcome cl))
        let s1 ← LeanIn.Net.Tcp.PinnedClient.send pc "released".toUTF8
        asyncIO (Rec.put rec "releasedSend" (netOutcome s1))
        let s2 ← LeanIn.Net.Tcp.PinnedClient.sendAll pc #["released".toUTF8]
        asyncIO (Rec.put rec "releasedSendAll" (netOutcome s2))
    -- Connection 4: finish idempotence, exact write-side-shut-down refusal, and a still-readable byte.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-controls connect4: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect4" "ok")
        let stream := LeanIn.Net.Tcp.PinnedClient.connectedStream
        let f1 ← LeanIn.Net.ConnectedStream.finish stream pc
        asyncIO (Rec.put rec "finish1" (finishOutcome f1))
        let f2 ← LeanIn.Net.ConnectedStream.finish stream pc
        asyncIO (Rec.put rec "finish2" (finishOutcome f2))
        let ws ← LeanIn.Net.Tcp.PinnedClient.send pc "shut".toUTF8
        asyncIO (Rec.put rec "writeShutSend" (netOutcome ws))
        let wsa ← LeanIn.Net.Tcp.PinnedClient.sendAll pc #["shut".toUTF8]
        asyncIO (Rec.put rec "writeShutSendAll" (netOutcome wsa))
        let rd ← LeanIn.Net.Tcp.PinnedClient.recv pc 1
        asyncIO (Rec.put rec "recvAfterFinish" (recvWord rd))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "close4" (netOutcome cl))
    -- Connection 5: a synchronized peer RST gives a typed write failure twice, with no new peer bytes.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-controls connect5: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect5" "ok")
        let marker ← LeanIn.Net.Tcp.PinnedClient.send pc "sync-marker\n".toUTF8
        if !(match marker with | .ok () => true | _ => false) then
          failAsync s!"PFP1 send-controls marker send failed: {netOutcome marker}"
        let ack ← asyncIO (IO.FS.readFile ⟨ackPath⟩)
        asyncIO (Rec.put rec "resetAck" (if ack.trimAscii.toString == "reset" then "reset" else "bad"))
        let rs1 ← LeanIn.Net.Tcp.PinnedClient.send pc "reset-probe".toUTF8
        let rs2 ← LeanIn.Net.Tcp.PinnedClient.send pc "reset-probe".toUTF8
        asyncIO (Rec.put rec "resetSend1" (netOutcome rs1))
        asyncIO (Rec.put rec "resetSend2" (netOutcome rs2))
        asyncIO (Rec.put rec "resetSame" (if sameIoError rs1 rs2 then "1" else "0"))
    -- Connection 6: a fresh owner success control.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP1 send-controls connect6: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect6" "ok")
        let cs ← LeanIn.Net.Tcp.PinnedClient.send pc "control-ok".toUTF8
        asyncIO (Rec.put rec "controlSend" (netOutcome cs))
        let cc ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "controlClose" (netOutcome cc))
  emitRecordCase rec "PFP1" "send-controls" pfp1SendControlsKeys
  pure 0

-- --- PFP2 behavior arms -------------------------------------------------------------------------

private def pfp2SuffixEofKeys : List String :=
  ["done", "connectBarrier", "firstNone", "recv1", "recv2", "recv3", "recv4", "recv5", "recv6",
   "closeBarrier", "controlConnect", "control1", "control2", "controlClose"]

private def runPfp2SuffixEof (port : UInt16) (gate1 gate2 : String) : IO UInt32 := do
  let rec ← Rec.new pfp2SuffixEofKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 recv-suffix-eof connect1: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connectBarrier" "ok")
        let hooks ← asyncIO LeanIn.Runtime.Hooks.new
        let hc ← asyncIO LeanIn.Runtime.HarnessClock.new
        let clock := LeanIn.Runtime.HarnessClock.clock hc
        let j ← asyncIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
        let c ← asyncIO LeanIn.Task.Cancel.new
        asyncIO (LeanIn.Task.Join.resolveFirst j (LeanIn.Runtime.sharedPush e) ())
        let stop : LeanIn.Task.Task Unit := ⟨j, c⟩
        let r0 ← LeanIn.Net.Tcp.PinnedClient.recv? pc hooks clock stop none
        asyncIO (Rec.put rec "firstNone" (optOptWord r0))
        asyncIO (writeFifo gate1 "go")
        let r1 ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "recv1" (recvWord r1))
        let r2 ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "recv2" (recvWord r2))
        let r3 ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "recv3" (recvWord r3))
        asyncIO (writeFifo gate2 "go")
        let r4 ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "recv4" (recvWord r4))
        let r5 ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "recv5" (recvWord r5))
        let r6 ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "recv6" (recvWord r6))
        let cl1 ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "closeBarrier" (netOutcome cl1))
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 recv-suffix-eof control connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "controlConnect" "ok")
        let c1 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "control1" (recvWord c1))
        let c2 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "control2" (recvWord c2))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "controlClose" (netOutcome cl))
  emitRecordCase rec "PFP2" "recv-suffix-eof" pfp2SuffixEofKeys
  pure 0

private def pfp2BusyKeys : List String :=
  ["done", "connect", "entered", "second", "send", "first", "second2", "close"]

private def runPfp2BusyRelease (port : UInt16) (gate1 gate2 : String) : IO UInt32 := do
  let rec ← Rec.new pfp2BusyKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 recv-busy connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect" "ok")
        let entered ← asyncIO (LeanIn.Task.Sync.Channel.new Unit 1)
        let h ← LeanIn.Task.Async.spawn (do
          let _ ← LeanIn.Task.Sync.Channel.send entered ()
          pure (← LeanIn.Net.Tcp.PinnedClient.recv pc 64))
        let er ← LeanIn.Task.Sync.Channel.recv entered
        let enterText := match er with
          | .value _ => "1"
          | .empty => "empty"
          | .closed => "closed"
        asyncIO (Rec.put rec "entered" enterText)
        let second ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "second" (netOutcome second))
        let sent ← LeanIn.Net.Tcp.PinnedClient.send pc "duplex".toUTF8
        asyncIO (Rec.put rec "send" (netOutcome sent))
        asyncIO (writeFifo gate1 "go")
        let first ← LeanIn.Task.Async.await h
        asyncIO (Rec.put rec "first" (recvWord first))
        asyncIO (writeFifo gate2 "go")
        let next ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "second2" (recvWord next))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "close" (netOutcome cl))
  emitRecordCase rec "PFP2" "recv-busy-release" pfp2BusyKeys
  pure 0

private def pfp2CloseKeys : List String :=
  ["done", "connect", "entered", "closeRole", "first", "after", "closeAgain"]

private def runPfp2Close (port : UInt16) : IO UInt32 := do
  let rec ← Rec.new pfp2CloseKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 recv-close connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connect" "ok")
        let entered ← asyncIO (LeanIn.Task.Sync.Channel.new Unit 1)
        let h ← LeanIn.Task.Async.spawn (do
          let _ ← LeanIn.Task.Sync.Channel.send entered ()
          pure (← LeanIn.Net.Tcp.PinnedClient.recv pc 64))
        let er ← LeanIn.Task.Sync.Channel.recv entered
        let enterText := match er with
          | .value _ => "1"
          | .empty => "empty"
          | .closed => "closed"
        asyncIO (Rec.put rec "entered" enterText)
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "closeRole" (netOutcome cl))
        let first ← LeanIn.Task.Async.await h
        asyncIO (Rec.put rec "first" (recvWord first))
        let after ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "after" (netOutcome after))
        let cl2 ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "closeAgain" (netOutcome cl2))
  emitRecordCase rec "PFP2" "recv-close" pfp2CloseKeys
  pure 0

private def pfp2ErrorKeys : List String :=
  ["done", "connectReset", "resetAck", "first", "second", "same", "controlConnect", "control1",
   "control2", "controlClose"]

private def runPfp2Error (port : UInt16) (ackPath : String) : IO UInt32 := do
  let rec ← Rec.new pfp2ErrorKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 recv-error reset connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "connectReset" "ok")
        let ack ← asyncIO (IO.FS.readFile ⟨ackPath⟩)
        asyncIO (Rec.put rec "resetAck" (if ack.trimAscii.toString == "reset" then "reset" else "bad"))
        let r1 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "first" (recvWord r1))
        let r2 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "second" (recvWord r2))
        asyncIO (Rec.put rec "same" (if sameErrorKind r1 r2 then "1" else "0"))
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 recv-error control connect: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "controlConnect" "ok")
        let c1 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "control1" (recvWord c1))
        let c2 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "control2" (recvWord c2))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "controlClose" (netOutcome cl))
  emitRecordCase rec "PFP2" "recv-error" pfp2ErrorKeys
  pure 0

private structure RecvCtx where
  hooks : LeanIn.Runtime.Hooks
  clock : LeanIn.Runtime.Clock
  stop : LeanIn.Task.Task Unit

private def mkRecvCtx (e : Exec) (resolved : Bool) : LeanIn.Task.Async RecvCtx := do
  let hooks ← asyncIO LeanIn.Runtime.Hooks.new
  let hc ← asyncIO LeanIn.Runtime.HarnessClock.new
  let j ← asyncIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let c ← asyncIO LeanIn.Task.Cancel.new
  if resolved then
    asyncIO (LeanIn.Task.Join.resolveFirst j (LeanIn.Runtime.sharedPush e) ())
  pure { hooks := hooks, clock := LeanIn.Runtime.HarnessClock.clock hc, stop := ⟨j, c⟩ }

private def clockAdapterA (hc : LeanIn.Runtime.HarnessClock) (entered : LeanIn.Task.Join Unit) :
    LeanIn.Runtime.Clock :=
  let base := LeanIn.Runtime.HarnessClock.clock hc
  { base with
    sleep := fun d => ⟨fun k ctx => do
      LeanIn.Task.Join.resolveFirst entered ctx.resumeShared ()
      (base.sleep d).step k ctx⟩ }

private def pfp2ControlledKeys : List String :=
  ["done", "stopConnect", "preStopNone", "stopRecv", "stopClose", "deadlineConnect",
   "deadlineResult", "deadlineAdvanced", "deadlineRecv", "deadlineClose", "sizedConnect",
   "sizedResult", "sizedNext", "sizedClose", "foundConnect", "foundResult", "foundNext",
   "foundClose", "cappedConnect", "cappedResult", "cappedNext", "cappedClose", "eofConnect",
   "eofResult", "eofClose", "emptyConnect", "emptyResult", "maxZeroResult", "emptyClose"]

private def runPfp2Controlled (port : UInt16) (g1 g2 g3 g4 g5 g6 : String) : IO UInt32 := do
  let rec ← Rec.new pfp2ControlledKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  runOwnerAsync e do
    -- Connection 1: pre-resolved stop consumes nothing; the next read returns the byte.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect1: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "stopConnect" "ok")
        let ctx ← mkRecvCtx e true
        let r0 ← LeanIn.Net.Tcp.PinnedClient.recv? pc ctx.hooks ctx.clock ctx.stop none
        asyncIO (Rec.put rec "preStopNone" (optOptWord r0))
        asyncIO (writeFifo g1 "go")
        let r1 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "stopRecv" (recvWord r1))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "stopClose" (netOutcome cl))
    -- Connection 2: HarnessClock virtual deadline, leaving the later peer byte unconsumed.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect2: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "deadlineConnect" "ok")
        let hooks ← asyncIO LeanIn.Runtime.Hooks.new
        let hc ← asyncIO LeanIn.Runtime.HarnessClock.new
        let enteredJoin ← asyncIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
        let clock := clockAdapterA hc enteredJoin
        let driverCancel ← asyncIO LeanIn.Task.Cancel.new
        let advRef ← asyncIO (Std.Mutex.new false)
        let driverTask ← LeanIn.Task.Async.spawn (do
          let _ ← LeanIn.Task.Async.await
            (show LeanIn.Task.Task Unit from ⟨enteredJoin, driverCancel⟩)
          let moved ← asyncIO (LeanIn.Runtime.HarnessClock.advance hc)
          asyncIO (advRef.atomically do set moved))
        let j ← asyncIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
        let c ← asyncIO LeanIn.Task.Cancel.new
        let stop : LeanIn.Task.Task Unit := ⟨j, c⟩
        let r ← (LeanIn.Net.Tcp.PinnedClient.transport).recv? hooks clock pc stop
          (some (1 : Std.Time.Millisecond.Offset))
        asyncIO (Rec.put rec "deadlineResult" (optOptWord r))
        let _ ← LeanIn.Task.Async.await driverTask
        let advanced ← asyncIO (advRef.atomically do pure (← get))
        asyncIO (Rec.put rec "deadlineAdvanced" (if advanced then "1" else "0"))
        asyncIO (writeFifo g2 "go")
        let r1 ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "deadlineRecv" (recvWord r1))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "deadlineClose" (netOutcome cl))
    -- Connection 3: recvSized? returns the sized prefix and retains the suffix.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect3: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "sizedConnect" "ok")
        asyncIO (writeFifo g3 "go")
        let ctx ← mkRecvCtx e false
        let r ← match (LeanIn.Net.Tcp.PinnedClient.transport).recvSized? with
          | some f => f ctx.hooks ctx.clock pc 2 ctx.stop none
          | none => pure (.error (.io "recvSized? absent"))
        asyncIO (Rec.put rec "sizedResult" (optOptWord r))
        let next ← LeanIn.Net.Tcp.PinnedClient.recv pc 2
        asyncIO (Rec.put rec "sizedNext" (recvWord next))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "sizedClose" (netOutcome cl))
    -- Connection 4: recvUntil? found followed by the retained suffix.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect4: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "foundConnect" "ok")
        asyncIO (writeFifo g4 "go")
        let ctx ← mkRecvCtx e false
        let r ← LeanIn.Net.Tcp.PinnedClient.recvUntil? pc "\r\n".toUTF8 64 ctx.hooks ctx.clock
          ctx.stop none
        asyncIO (Rec.put rec "foundResult" (recvUntilWord r))
        let next ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "foundNext" (recvWord next))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "foundClose" (netOutcome cl))
    -- Connection 5: recvUntil? capped restores every scanned byte.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect5: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "cappedConnect" "ok")
        asyncIO (writeFifo g5 "go")
        let ctx ← mkRecvCtx e false
        let r ← LeanIn.Net.Tcp.PinnedClient.recvUntil? pc "\n".toUTF8 3 ctx.hooks ctx.clock
          ctx.stop none
        asyncIO (Rec.put rec "cappedResult" (recvUntilWord r))
        let next ← LeanIn.Net.Tcp.PinnedClient.recv pc 64
        asyncIO (Rec.put rec "cappedNext" (recvWord next))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "cappedClose" (netOutcome cl))
    -- Connection 6: recvUntil? eof carries the collected bytes.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect6: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "eofConnect" "ok")
        asyncIO (writeFifo g6 "go")
        let ctx ← mkRecvCtx e false
        let r ← LeanIn.Net.Tcp.PinnedClient.recvUntil? pc "\n".toUTF8 64 ctx.hooks ctx.clock
          ctx.stop none
        asyncIO (Rec.put rec "eofResult" (recvUntilWord r))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "eofClose" (netOutcome cl))
    -- Connection 7: empty delimiter and maxLen = 0 controls.
    match ← LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port) with
    | .error err => failAsync s!"PFP2 controlled connect7: {netText err}"
    | .ok pc =>
        asyncIO (Rec.put rec "emptyConnect" "ok")
        let ctx ← mkRecvCtx e false
        let r1 ← LeanIn.Net.Tcp.PinnedClient.recvUntil? pc ByteArray.empty 5 ctx.hooks ctx.clock
          ctx.stop none
        asyncIO (Rec.put rec "emptyResult" (recvUntilWord r1))
        let r2 ← LeanIn.Net.Tcp.PinnedClient.recvUntil? pc "\n".toUTF8 0 ctx.hooks ctx.clock
          ctx.stop none
        asyncIO (Rec.put rec "maxZeroResult" (recvUntilWord r2))
        let cl ← LeanIn.Net.Tcp.PinnedClient.close pc
        asyncIO (Rec.put rec "emptyClose" (netOutcome cl))
  emitRecordCase rec "PFP2" "recv-controlled" pfp2ControlledKeys
  pure 0

private def putP4 (rec : Rec) (k v : String) : Runtime.Pinned Unit :=
  Runtime.Pinned.liftIO (α := Unit) (Rec.put rec k v)

private def recordPinnedE {α : Type} (rec : Rec) (key : String)
    (op : Runtime.Pinned (Except LeanIn.Net.Error α)) : Runtime.Pinned Unit := do
  let r ← op
  putP4 rec key (netOutcome r)

private def recordEAsync {α : Type} (rec : Rec) (key : String)
    (op : LeanIn.Task.EAsync LeanIn.Net.Error α) : Runtime.Pinned Unit := do
  let r ← Runtime.Pinned.awaitTask op
  putP4 rec key (netOutcome r)

private def pfp4ExchangeKeys : List String :=
  ["done", "ownerTid", "metric0Tid", "connect", "openSession", "openStream", "requestBody",
   "pump1", "pump2", "pump3", "sourceCloseCount", "responseBody", "resp1", "resp2", "resp3",
   "closeStream", "closeStream2", "closeSession", "closeSession2"]

private def runPfp4Exchange (routePortFile : String) (port : UInt16) : IO UInt32 := do
  let rec ← Rec.new pfp4ExchangeKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun _pc => do
    let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
    let m0 ← Runtime.Pinned.liftIO (α := Option Nat) (metricTid e 0)
    putP4 rec "ownerTid" (toString tid)
    putP4 rec "metric0Tid" (optNatText m0)
    match ← Runtime.Pinned.awaitTask
        (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port)) with
    | .error err => throw (IO.userError s!"PFP4 exchange connect: {netText err}")
    | .ok pc =>
      putP4 rec "connect" "ok"
      let idxRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let closeRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let source : LeanIn.Net.Tcp.PinnedBodySource := {
        next := do
          let i ← Runtime.Pinned.liftIO (α := Nat) (idxRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          match i with
          | 0 => pure (.ok (some "ab".toUTF8))
          | 1 => pure (.ok (some "cd".toUTF8))
          | _ => pure (.ok none)
        close := do
          let _ ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          pure (.ok ())
      }
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => throw (IO.userError s!"PFP4 exchange openSession: {netText err}")
      | .ok s =>
        putP4 rec "openSession" "ok"
        match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
        | .error err => throw (IO.userError s!"PFP4 exchange openStream: {netText err}")
        | .ok h =>
          putP4 rec "openStream" "ok"
          match ← LeanIn.Net.Tcp.StreamHandle.requestBody h with
          | .error err => throw (IO.userError s!"PFP4 exchange requestBody: {netText err}")
          | .ok _ =>
            putP4 rec "requestBody" "ok"
            let p1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
            putP4 rec "pump1" (recvWord p1)
            let p2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
            putP4 rec "pump2" (recvWord p2)
            let p3 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
            putP4 rec "pump3" (recvWord p3)
            let sc ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do pure (← get))
            putP4 rec "sourceCloseCount" (toString sc)
            match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
            | .error err => throw (IO.userError s!"PFP4 exchange responseBody: {netText err}")
            | .ok resp =>
              putP4 rec "responseBody" "ok"
              let r1 ← resp.next
              putP4 rec "resp1" (recvWord r1)
              let r2 ← resp.next
              putP4 rec "resp2" (recvWord r2)
              let r3 ← resp.next
              putP4 rec "resp3" (recvWord r3)
              let cs ← LeanIn.Net.Tcp.StreamHandle.close h
              putP4 rec "closeStream" (netOutcome cs)
              let cs2 ← LeanIn.Net.Tcp.StreamHandle.close h
              putP4 rec "closeStream2" (netOutcome cs2)
              let ss ← LeanIn.Net.Tcp.ClientSession.close s
              putP4 rec "closeSession" (netOutcome ss)
              let ss2 ← LeanIn.Net.Tcp.ClientSession.close s
              putP4 rec "closeSession2" (netOutcome ss2)
  let task ← startRouteTask e routePortFile body
  let outcome ← finishRouteTask task
  match outcome with
  | .ok () => pure ()
  | .error err =>
      throw (IO.userError s!"PFP4 exchange route: {errorKind err}: {errorText err}")
  emitRecordCase rec "PFP4" "exchange" pfp4ExchangeKeys
  pure 0

private def pfp4TeardownKeys : List String :=
  ["done", "cleanConnect", "cleanOpenSession", "cleanOpenStream", "cleanPump1", "cleanPump2",
   "cleanResponseBody", "cleanResp1", "cleanResp2", "cleanCloseStream1", "cleanOpenStream2",
   "cleanCloseStream2", "cleanCloseStream2Again", "cleanCloseStream1Again", "cleanCloseSession",
   "cleanCloseSessionAgain", "cleanClosedClientSend", "dirtyConnect", "dirtyOpenSession",
   "dirtyOpenStream", "dirtyPumpEntered", "dirtyPumpBusy", "dirtyPump1", "dirtyResponseBody",
   "dirtyRespEntered", "dirtyRespBusy", "dirtyRespCloseBusy", "dirtyCancel1", "dirtyRespAfterCancel",
   "dirtyCancel2", "dirtyCloseStream", "dirtyCancelAfterClose", "dirtyCloseStreamAgain",
   "dirtyOpenStreamClosed", "dirtySessionClose", "dirtySessionCloseAgain", "dirtyClosedClientSend",
   "dirtySourceCloseCount", "dirtySourceNextCount"]

private def runPfp4Teardown (cleanPort dirtyPort : UInt16) : IO UInt32 := do
  let rec ← Rec.new pfp4TeardownKeys
  let eClean ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let cleanBody : Runtime.Pinned Unit := do
    match ← Runtime.Pinned.awaitTask
        (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback cleanPort)) with
    | .error err => throw (IO.userError s!"PFP4 teardown clean connect: {netText err}")
    | .ok pc =>
      putP4 rec "cleanConnect" "ok"
      let idxRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let source : LeanIn.Net.Tcp.PinnedBodySource := {
        next := do
          let i ← Runtime.Pinned.liftIO (α := Nat) (idxRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          match i with
          | 0 => pure (.ok (some "req".toUTF8))
          | _ => pure (.ok none)
        close := pure (.ok ())
      }
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => throw (IO.userError s!"PFP4 teardown clean openSession: {netText err}")
      | .ok s =>
        putP4 rec "cleanOpenSession" "ok"
        match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
        | .error err => throw (IO.userError s!"PFP4 teardown clean openStream: {netText err}")
        | .ok h =>
          putP4 rec "cleanOpenStream" "ok"
          let p1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
          putP4 rec "cleanPump1" (recvWord p1)
          let p2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
          putP4 rec "cleanPump2" (recvWord p2)
          match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
          | .error err => throw (IO.userError s!"PFP4 teardown clean responseBody: {netText err}")
          | .ok resp =>
            putP4 rec "cleanResponseBody" "ok"
            let r1 ← resp.next
            putP4 rec "cleanResp1" (recvWord r1)
            let r2 ← resp.next
            putP4 rec "cleanResp2" (recvWord r2)
            let c1 ← LeanIn.Net.Tcp.StreamHandle.close h
            putP4 rec "cleanCloseStream1" (netOutcome c1)
            let trivial : LeanIn.Net.Tcp.PinnedBodySource := {
              next := Runtime.Pinned.ret (.ok (none : Option ByteArray))
              close := Runtime.Pinned.ret (.ok ())
            }
            match ← LeanIn.Net.Tcp.ClientSession.openStream s trivial with
            | .error err => throw (IO.userError s!"PFP4 teardown openStream2: {netText err}")
            | .ok h2 =>
              putP4 rec "cleanOpenStream2" "ok"
              let c2 ← LeanIn.Net.Tcp.StreamHandle.close h2
              putP4 rec "cleanCloseStream2" (netOutcome c2)
              let c2b ← LeanIn.Net.Tcp.StreamHandle.close h2
              putP4 rec "cleanCloseStream2Again" (netOutcome c2b)
              let c1b ← LeanIn.Net.Tcp.StreamHandle.close h
              putP4 rec "cleanCloseStream1Again" (netOutcome c1b)
              let sc ← LeanIn.Net.Tcp.ClientSession.close s
              putP4 rec "cleanCloseSession" (netOutcome sc)
              let sc2 ← LeanIn.Net.Tcp.ClientSession.close s
              putP4 rec "cleanCloseSessionAgain" (netOutcome sc2)
              let cs ← Runtime.Pinned.awaitTask (LeanIn.Net.Tcp.PinnedClient.send pc "closed".toUTF8)
              putP4 rec "cleanClosedClientSend" (netOutcome cs)
  runFreshPinned eClean cleanBody
  let eDirty ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let dirtyBody : Runtime.Pinned Unit := do
    match ← Runtime.Pinned.awaitTask
        (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback dirtyPort)) with
    | .error err => throw (IO.userError s!"PFP4 teardown dirty connect: {netText err}")
    | .ok pc =>
      putP4 rec "dirtyConnect" "ok"
      let entered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
      let release ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
      let nextRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let closeRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let source : LeanIn.Net.Tcp.PinnedBodySource := {
        next := do
          let i ← Runtime.Pinned.liftIO (α := Nat) (nextRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          if i == 0 then do
            let _ ← signalChannel eDirty entered ()
            let r ← recvChannelP release
            match r with
            | .value _ => pure (.ok (some "chunk".toUTF8))
            | _ => pure (.error (.io "release channel closed"))
          else pure (.ok none)
        close := do
          let _ ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          pure (.ok ())
      }
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => throw (IO.userError s!"PFP4 teardown dirty openSession: {netText err}")
      | .ok s =>
        putP4 rec "dirtyOpenSession" "ok"
        match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
        | .error err => throw (IO.userError s!"PFP4 teardown dirty openStream: {netText err}")
        | .ok h =>
          putP4 rec "dirtyOpenStream" "ok"
          let hp ← Runtime.Pinned.spawn (LeanIn.Net.Tcp.StreamHandle.pumpRequest h)
          let er ← recvChannelP entered
          let enterText := match er with
            | .value _ => "1"
            | .empty => "empty"
            | .closed => "closed"
          putP4 rec "dirtyPumpEntered" enterText
          let busy ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
          putP4 rec "dirtyPumpBusy" (recvWord busy)
          let _ ← signalChannel eDirty release ()
          let p1 ← Runtime.Pinned.await hp
          putP4 rec "dirtyPump1" (recvWord p1)
          match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
          | .error err => throw (IO.userError s!"PFP4 teardown dirty responseBody: {netText err}")
          | .ok resp =>
            putP4 rec "dirtyResponseBody" "ok"
            let respEntered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
            let hr ← Runtime.Pinned.spawn (do
              let _ ← signalChannel eDirty respEntered ()
              resp.next)
            let rer ← recvChannelP respEntered
            let rentText := match rer with
              | .value _ => "1"
              | .empty => "empty"
              | .closed => "closed"
            putP4 rec "dirtyRespEntered" rentText
            let rBusy ← resp.next
            putP4 rec "dirtyRespBusy" (netOutcome rBusy)
            let rCloseBusy ← resp.close
            putP4 rec "dirtyRespCloseBusy" (netOutcome rCloseBusy)
            let c1 ← LeanIn.Net.Tcp.StreamHandle.cancel h
            putP4 rec "dirtyCancel1" (netOutcome c1)
            let rr ← Runtime.Pinned.await hr
            putP4 rec "dirtyRespAfterCancel" (recvWord rr)
            let c1b ← LeanIn.Net.Tcp.StreamHandle.cancel h
            putP4 rec "dirtyCancel2" (netOutcome c1b)
            let clh ← LeanIn.Net.Tcp.StreamHandle.close h
            putP4 rec "dirtyCloseStream" (netOutcome clh)
            let c1c ← LeanIn.Net.Tcp.StreamHandle.cancel h
            putP4 rec "dirtyCancelAfterClose" (netOutcome c1c)
            let clh2 ← LeanIn.Net.Tcp.StreamHandle.close h
            putP4 rec "dirtyCloseStreamAgain" (netOutcome clh2)
            let trivial : LeanIn.Net.Tcp.PinnedBodySource := {
              next := Runtime.Pinned.ret (.ok (none : Option ByteArray))
              close := Runtime.Pinned.ret (.ok ())
            }
            let os ← LeanIn.Net.Tcp.ClientSession.openStream s trivial
            putP4 rec "dirtyOpenStreamClosed" (netOutcome os)
            let sc ← LeanIn.Net.Tcp.ClientSession.close s
            putP4 rec "dirtySessionClose" (netOutcome sc)
            let sc2 ← LeanIn.Net.Tcp.ClientSession.close s
            putP4 rec "dirtySessionCloseAgain" (netOutcome sc2)
            let cs ← Runtime.Pinned.awaitTask (LeanIn.Net.Tcp.PinnedClient.send pc "closed".toUTF8)
            putP4 rec "dirtyClosedClientSend" (netOutcome cs)
            let cc ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do pure (← get))
            putP4 rec "dirtySourceCloseCount" (toString cc)
            let nc ← Runtime.Pinned.liftIO (α := Nat) (nextRef.atomically do pure (← get))
            putP4 rec "dirtySourceNextCount" (toString nc)
  runFreshPinned eDirty dirtyBody
  emitRecordCase rec "PFP4" "teardown" pfp4TeardownKeys
  pure 0

private def connectNoOwnerMatch
    (r : Option (Except LeanIn.Net.Error LeanIn.Net.Tcp.PinnedClient)) : String :=
  match r with
  | some (.error (.io m)) =>
      if m == LeanIn.Net.Tcp.PinnedClient.pinnedClientConnectNoOwnerMessage then "1" else "0"
  | _ => "0"

private def pfp4OwnerRefusalKeys : List String :=
  ["done", "ownerTid", "metric0Tid", "connect", "openSession", "openStream", "requestBody",
   "responseBody", "foreignSettlement", "foreignBodyTid", "worker1Tid", "fSend", "fSendAll",
   "fRecv", "fRecvQ", "fRecvUntilQ", "fRecvSizedQ", "fClose", "fFinish", "fOpenSession",
   "fOpenStream", "fSessionClose", "fRequestBody", "fResponseBody", "fRequestNext",
   "fRequestClose", "fResponseNext", "fResponseClose", "fPumpRequest", "fFinishRequest",
   "fCancel", "fCloseStream", "foreignSourceNextCount", "foreignSourceCloseCount",
   "ownerPump1", "ownerPump2", "ownerResp1", "ownerResp2", "ownerCloseStream",
   "ownerCloseSession", "ownerSourceCloseCount", "unboundConnect", "unboundMatch"]

private def runPfp4OwnerRefusal (port : UInt16) : IO UInt32 := do
  let rec ← Rec.new pfp4OwnerRefusalKeys
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriersFrom e 1 1
  let body : Runtime.Pinned Unit := do
    let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
    let m0 ← Runtime.Pinned.liftIO (α := Option Nat) (metricTid e 0)
    putP4 rec "ownerTid" (toString tid)
    putP4 rec "metric0Tid" (optNatText m0)
    match ← Runtime.Pinned.awaitTask
        (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port)) with
    | .error err => throw (IO.userError s!"PFP4 owner-refusal connect: {netText err}")
    | .ok pc =>
      putP4 rec "connect" "ok"
      let nextRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let closeRef ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
      let source : LeanIn.Net.Tcp.PinnedBodySource := {
        next := do
          let i ← Runtime.Pinned.liftIO (α := Nat) (nextRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          match i with
          | 0 => pure (.ok (some "owner-req".toUTF8))
          | _ => pure (.ok none)
        close := do
          let _ ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do
            let cur ← get
            set (cur + 1)
            pure cur)
          pure (.ok ())
      }
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => throw (IO.userError s!"PFP4 owner-refusal openSession: {netText err}")
      | .ok s =>
        putP4 rec "openSession" "ok"
        match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
        | .error err => throw (IO.userError s!"PFP4 owner-refusal openStream: {netText err}")
        | .ok h =>
          putP4 rec "openStream" "ok"
          match ← LeanIn.Net.Tcp.StreamHandle.requestBody h with
          | .error err => throw (IO.userError s!"PFP4 owner-refusal requestBody: {netText err}")
          | .ok req =>
            putP4 rec "requestBody" "ok"
            match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
            | .error err => throw (IO.userError s!"PFP4 owner-refusal responseBody: {netText err}")
            | .ok resp =>
              putP4 rec "responseBody" "ok"
              let hooks ← Runtime.Pinned.liftIO (α := _) LeanIn.Runtime.Hooks.new
              let hc ← Runtime.Pinned.liftIO (α := _) LeanIn.Runtime.HarnessClock.new
              let clock := LeanIn.Runtime.HarnessClock.clock hc
              let sj ← Runtime.Pinned.liftIO (α := _)
                (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
              let scancel ← Runtime.Pinned.liftIO (α := _) LeanIn.Task.Cancel.new
              let stop : LeanIn.Task.Task Unit := ⟨sj, scancel⟩
              let foreignBody : Runtime.Pinned Unit := do
                let ftid ← Runtime.Pinned.liftIO (α := Nat) tidNow
                putP4 rec "foreignBodyTid" (toString ftid)
                recordEAsync rec "fSend" (LeanIn.Net.Tcp.PinnedClient.send pc "foreign".toUTF8)
                recordEAsync rec "fSendAll"
                  (LeanIn.Net.Tcp.PinnedClient.sendAll pc #["foreign".toUTF8])
                recordEAsync rec "fRecv" (LeanIn.Net.Tcp.PinnedClient.recv pc 64)
                recordEAsync rec "fRecvQ"
                  (LeanIn.Net.Tcp.PinnedClient.recv? pc hooks clock stop none)
                recordEAsync rec "fRecvUntilQ"
                  (LeanIn.Net.Tcp.PinnedClient.recvUntil? pc "\n".toUTF8 8 hooks clock stop none)
                match (LeanIn.Net.Tcp.PinnedClient.transport).recvSized? with
                | some f =>
                    recordEAsync rec "fRecvSizedQ" (f hooks clock pc 8 stop none)
                | none =>
                    putP4 rec "fRecvSizedQ" "error:io:recvSized? absent"
                recordEAsync rec "fClose" (LeanIn.Net.Tcp.PinnedClient.close pc)
                let fr ← Runtime.Pinned.awaitTask
                  (LeanIn.Net.ConnectedStream.finish LeanIn.Net.Tcp.PinnedClient.connectedStream pc)
                putP4 rec "fFinish" (finishOutcome fr)
                recordPinnedE rec "fOpenSession" (LeanIn.Net.Tcp.PinnedClient.openSession pc)
                let foreignSource : LeanIn.Net.Tcp.PinnedBodySource := {
                  next := Runtime.Pinned.ret (.ok (none : Option ByteArray))
                  close := Runtime.Pinned.ret (.ok ())
                }
                recordPinnedE rec "fOpenStream"
                  (LeanIn.Net.Tcp.ClientSession.openStream s foreignSource)
                recordPinnedE rec "fSessionClose" (LeanIn.Net.Tcp.ClientSession.close s)
                recordPinnedE rec "fRequestBody" (LeanIn.Net.Tcp.StreamHandle.requestBody h)
                recordPinnedE rec "fResponseBody" (LeanIn.Net.Tcp.StreamHandle.responseBody h)
                recordPinnedE rec "fRequestNext" req.next
                recordPinnedE rec "fRequestClose" req.close
                recordPinnedE rec "fResponseNext" resp.next
                recordPinnedE rec "fResponseClose" resp.close
                recordPinnedE rec "fPumpRequest" (LeanIn.Net.Tcp.StreamHandle.pumpRequest h)
                recordPinnedE rec "fFinishRequest" (LeanIn.Net.Tcp.StreamHandle.finishRequest h)
                recordPinnedE rec "fCancel" (LeanIn.Net.Tcp.StreamHandle.cancel h)
                recordPinnedE rec "fCloseStream" (LeanIn.Net.Tcp.StreamHandle.close h)
                pure ()
              match ← Runtime.Pinned.awaitTask (Runtime.Pinned.startOn e 1 foreignBody) with
              | .error _ => putP4 rec "foreignSettlement" "refused"
              | .ok entry =>
                  let settled ← Runtime.Pinned.awaitTask (Runtime.PinnedEntry.await entry)
                  putP4 rec "foreignSettlement" (settleText settled)
              let tids ← Runtime.Pinned.liftIO (α := List UInt64) (Runtime.Carriers.tids carriers)
              match listAt? (tids.map (fun t => t.toNat)) 0 with
              | some t => putP4 rec "worker1Tid" (toString t)
              | none => throw (IO.userError "PFP4 owner-refusal: worker-1 carrier recorded no tid")
              let fnc ← Runtime.Pinned.liftIO (α := Nat) (nextRef.atomically do pure (← get))
              let fcc ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do pure (← get))
              putP4 rec "foreignSourceNextCount" (toString fnc)
              putP4 rec "foreignSourceCloseCount" (toString fcc)
              let p1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP4 rec "ownerPump1" (recvWord p1)
              let p2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP4 rec "ownerPump2" (recvWord p2)
              let r1 ← resp.next
              putP4 rec "ownerResp1" (recvWord r1)
              let r2 ← resp.next
              putP4 rec "ownerResp2" (recvWord r2)
              let cs ← LeanIn.Net.Tcp.StreamHandle.close h
              putP4 rec "ownerCloseStream" (netOutcome cs)
              let ss ← LeanIn.Net.Tcp.ClientSession.close s
              putP4 rec "ownerCloseSession" (netOutcome ss)
              let occ ← Runtime.Pinned.liftIO (α := Nat) (closeRef.atomically do pure (← get))
              putP4 rec "ownerSourceCloseCount" (toString occ)
  try
    runFreshPinned e body
    let cell ← IO.mkRef
      (none : Option (Except LeanIn.Net.Error LeanIn.Net.Tcp.PinnedClient))
    LeanIn.Async.awaitOp (LeanIn.Runtime.sharedPush e)
      (LeanIn.Net.Tcp.PinnedClient.connect (LeanIn.Runtime.loopback port))
      (fun r => cell.set (some r))
    let unbound ← cell.get
    Rec.put rec "unboundConnect"
      (match unbound with | some r => netOutcome r | none => "none")
    Rec.put rec "unboundMatch" (connectNoOwnerMatch unbound)
    emitRecordCase rec "PFP4" "owner-refusal" pfp4OwnerRefusalKeys
    pure 0
  finally
    try
      LeanIn.Runtime.Carriers.stop carriers
    finally
      LeanIn.Runtime.Carriers.join carriers

public def main (args : List String) : IO UInt32 := do
  try
    match args with
    | ["arm", "connless"] => runConnlessArm
    | ["arm", "lift", portFile] => runLiftArm portFile
    | ["arm", "close", portFile] => runCloseArm portFile
    | ["arm", "stop-closed", portFile] => runStopClosedArm portFile
    | ["arm", "stop-open", portFile] => runStopOpenArm portFile
    | ["arm", "foreign", portFile] => runForeignArm portFile
    | ["measure", mode, nStr] => do
        let n ← parseNat nStr
        runConnlessMeasure mode n
    | ["measure", mode, nStr, portFile] => do
        let n ← parseNat nStr
        runConnMeasure mode n portFile
    | ["measure-pfp", mode, nStr, portStr] => do
        let n ← parseNatArg nStr
        let port ← parsePort portStr
        match mode with
        | "send-full" | "sendall-full" => runPfp1Measure mode n port
        | "recv-eof" | "recv-suffix" | "recv-wait" => runPfp2Measure mode n port
        | "pure-gates" => runPfp4Measure n port
        | _ => throw (IO.userError s!"unknown measure-pfp mode: {mode}")
    | ["pfp1", "send-eager", portStr] => parsePort portStr >>= runPfp1SendEager
    | ["pfp1", "send-partial", portStr, gate] => do
        let port ← parsePort portStr
        runPfp1SendPartial port gate
    | ["pfp1", "send-controls", portStr, gate, ack] => do
        let port ← parsePort portStr
        runPfp1SendControls port gate ack
    | ["pfp2", "recv-suffix-eof", portStr, g1, g2] => do
        let port ← parsePort portStr
        runPfp2SuffixEof port g1 g2
    | ["pfp2", "recv-busy-release", portStr, g1, g2] => do
        let port ← parsePort portStr
        runPfp2BusyRelease port g1 g2
    | ["pfp2", "recv-close", portStr] => parsePort portStr >>= runPfp2Close
    | ["pfp2", "recv-error", portStr, ack] => do
        let port ← parsePort portStr
        runPfp2Error port ack
    | ["pfp2", "recv-controlled", portStr, g1, g2, g3, g4, g5, g6] => do
        let port ← parsePort portStr
        runPfp2Controlled port g1 g2 g3 g4 g5 g6
    | ["pfp4", "exchange", routePortStr, portStr] => do
        let routePortFile := routePortStr
        let port ← parsePort portStr
        runPfp4Exchange routePortFile port
    | ["pfp4", "teardown", p1, p2] => do
        let port1 ← parsePort p1
        let port2 ← parsePort p2
        runPfp4Teardown port1 port2
    | ["pfp4", "owner-refusal", portStr] => parsePort portStr >>= runPfp4OwnerRefusal
    | _ =>
        IO.eprintln "usage: arm ... | measure ... | measure-pfp ... | pfp1 ... | pfp2 ... | pfp4 ..."
        pure 2
  catch err =>
    IO.eprintln s!"pinned-client-fastpath-contract: setup failure: {err}"
    pure 2

end PinnedClientFastpathContract

public def main (args : List String) : IO UInt32 :=
  PinnedClientFastpathContract.main args
