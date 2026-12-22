import LeanIn.Runtime.Net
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
    | _ =>
        IO.eprintln "usage: arm <connless|lift|close|stop-closed|stop-open|foreign> [portFile] | measure <mode> <N> [portFile]"
        pure 2
  catch err =>
    IO.eprintln s!"pinned-client-fastpath-contract: setup failure: {err}"
    pure 2

end PinnedClientFastpathContract

public def main (args : List String) : IO UInt32 :=
  PinnedClientFastpathContract.main args
