module

import LeanIn

/-!
# Pinned.spawn first-step placement contract caller

Public-API-only caller for `tests/pinned-spawn-first-step-contract.md`. Compiled into mktemp scratch and linked
with the unchanged loopback peer fixture; emits one structured record per selected scenario.
-/

open LeanIn

namespace PinnedSpawnFirstStepContract

@[extern "ol_peer_start"] opaque peerStart : IO UInt32
@[extern "ol_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "ol_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  let s := match e with
    | .userError msg => msg
    | _              => toString e
  (s.replace "|" "/").replace "\n" " "

private def optNatText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← Sched.Executor.metrics e with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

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
  let clean := ((v.replace "|" "/").replace "\n" " ").replace "\r" " "
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.read (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do pure ((← get).find? (fun kv => kv.1 == k))
  match found with
  | some (_, v) => pure v
  | none        => pure "none"

private def Rec.emit (r : Rec) (caseId : String) (keys : List String) : IO Unit := do
  let mut line := s!"record:pinnedSpawnFirstStep|case={caseId}"
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← Rec.read r k)
  line := line ++ "|done=1"
  IO.println line
  (← IO.getStdout).flush

/-- A child body that performs one owner-only public action, recording its thread id on success and
converting the typed pinned failure into a record value. -/
private def childBody (label : String) (tidCell : Std.Mutex (Option Nat)) : Runtime.Pinned String := do
  let attempt : Runtime.Pinned (Except IO.Error Unit) := do
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let tid ← tidNow
      tidCell.atomically do set (some tid)
      pure ())
    pure (.ok ())
  let res ← Runtime.Pinned.handle attempt (fun err => pure (.error err))
  match res with
  | .ok () => pure s!"{label}=ok"
  | .error err => pure s!"{label}=error:{errorKind err}:{errorText err}"

/-- The shared spawn scenario body: spawn a target child and a control child, release a marker onto the
shared inject after waking every owner loop, block the owner lane, then await both children and record what
each observed. On the base route the first spawn occupies the owner pool's LIFO slot and the second spawn
displaces it into the owner ring, where the other carrier can steal it; the owner lane is blocked while the
sibling runs. On the fixed route both first steps sit on the owner's pinned lane behind the blocked step. -/
private def spawnScenarioBody (e : Runtime.Executor 256) (rec : Rec) : Runtime.Pinned Unit := do
  let setup : Runtime.Pinned (Except IO.Error Unit) := do
    let ownerTid ← Runtime.PinnedConn.liftIO (α := Nat) tidNow
    let lane? ← Runtime.Pinned.awaitTask Task.Async.currentOwnerLane?
    let ownerWorker : String :=
      match lane? with
      | some (_, w) => toString w
      | none => "none"
    let tids ← Runtime.PinnedConn.liftIO (α := List Nat) (metricTids e)
    let targetTidCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex (Option Nat)) (Std.Mutex.new none)
    let controlTidCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex (Option Nat)) (Std.Mutex.new none)
    let markerTidCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex (Option Nat)) (Std.Mutex.new none)
    let release ← Runtime.PinnedConn.liftIO (α := Event) Event.new
    let target ← Runtime.Pinned.spawn (childBody "target" targetTidCell)
    let control ← Runtime.Pinned.spawn (childBody "control" controlTidCell)
    let marker : Task.Item := Task.Item.ofAction (do
      let tid ← tidNow
      markerTidCell.atomically do set (some tid)
      Event.signal release)
    Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← liftM (Runtime.sharedPush e marker)
      liftM Runtime.wakeOwnerLoops)
    Runtime.PinnedConn.liftIO (α := Unit) (Event.wait release)
    let targetRes ← Runtime.Pinned.handle
      (do let v ← Runtime.Pinned.await target; pure (Except.ok v : Except IO.Error String))
      (fun err => pure (.error err))
    let controlRes ← Runtime.Pinned.handle
      (do let v ← Runtime.Pinned.await control; pure (Except.ok v : Except IO.Error String))
      (fun err => pure (.error err))
    let targetTid ← Runtime.PinnedConn.liftIO (α := Option Nat)
      (targetTidCell.atomically do pure (← get))
    let controlTid ← Runtime.PinnedConn.liftIO (α := Option Nat)
      (controlTidCell.atomically do pure (← get))
    let markerTid ← Runtime.PinnedConn.liftIO (α := Option Nat)
      (markerTidCell.atomically do pure (← get))
    Runtime.PinnedConn.liftIO (α := Unit) (do
      rec.put "ownerTid" (toString ownerTid)
      rec.put "ownerWorker" ownerWorker
      rec.put "markerTid" (optNatText markerTid)
      rec.put "targetResult" (match targetRes with
        | .ok v => v
        | .error err => s!"awaitError:{errorKind err}:{errorText err}")
      rec.put "targetTid" (optNatText targetTid)
      rec.put "controlResult" (match controlRes with
        | .ok v => v
        | .error err => s!"awaitError:{errorKind err}:{errorText err}")
      rec.put "controlTid" (optNatText controlTid))
    pure (.ok ())
  let _ ← Runtime.Pinned.handle setup (fun err => do
    let _ ← Runtime.Pinned.ret ()
    pure (.error err))
  pure ()

private def resolveMarkerWorker (e : Runtime.Executor 256) (rec : Rec) : IO Unit := do
  let markerTid := (← Rec.read rec "markerTid").toNat!
  let tids ← metricTids e
  rec.put "markerWorker" (optNatText (workerOf tids markerTid))

private def startGroupRoute (e : Runtime.Executor 256) (p : Nat)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO (UInt16 × _root_.Task (Except IO.Error Unit)) := do
  let portCell ← Std.Mutex.new (none : Option UInt16)
  let readyEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a =>
        portCell.atomically do set (some a.port)
        Event.signal readyEv
    | .v6 _ => pure ()
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) p
        (Runtime.loopback 0) (some 1) true announce body
      match outcome with
      | .ok () => pure ()
      | .error err =>
          throw (IO.userError s!"group route reported: {errorKind err}:{errorText err}"))
      _root_.Task.Priority.dedicated
  Event.wait readyEv
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "pinned-spawn-first-step: the group route published no port")
  pure (port, task)

private def peerConnectOk (port : UInt16) : IO Unit := do
  let slot ← peerConnect port.toUInt32
  if slot == 0xffffffff then
    throw (IO.userError "pinned-spawn-first-step: the loopback client could not connect")
  pure ()

private def runPS1 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let rec ← Rec.new [
    ("case", "PS1"), ("ownerTid", "none"), ("ownerWorker", "none"), ("markerTid", "none"),
    ("markerWorker", "none"), ("targetResult", "none"), ("targetTid", "none"),
    ("controlResult", "none"), ("controlTid", "none")]
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun _ =>
    spawnScenarioBody e rec
  let (port, serverTask) ← startGroupRoute e 2 body
  peerConnectOk port
  let outcome ← IO.wait serverTask
  match outcome with
  | .ok () => pure ()
  | .error err =>
      throw (IO.userError s!"pinned-spawn-first-step: group route task failed: {errorText err}")
  resolveMarkerWorker e rec
  Rec.emit rec "PS1"
    ["ownerTid", "ownerWorker", "markerTid", "markerWorker", "targetResult", "targetTid",
     "controlResult", "controlTid"]
  return 0

private abbrev AsyncUnit := Task.Async Unit
private abbrev ConnectExit (α : Type) := Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit α)

private def runPS2 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let rec ← Rec.new [
    ("case", "PS2"), ("ownerTid", "none"), ("ownerWorker", "none"), ("markerTid", "none"),
    ("markerWorker", "none"), ("targetResult", "none"), ("targetTid", "none"),
    ("controlResult", "none"), ("controlTid", "none"), ("connectExit", "none")]
  let peerPort ← peerStart
  if peerPort == 0 then
    throw (IO.userError "pinned-spawn-first-step: the loopback peer listener did not start")
  let addr := Runtime.loopback peerPort.toUInt16
  let carriers ← Runtime.startCarriersFrom e 1 1
  let caller : AsyncUnit := do
    let res ← Runtime.connectPinned e addr (5000 : UInt32) (fun _pc => do
      spawnScenarioBody e rec
      pure (.ok ()))
    let exitText : String :=
      match res with
      | .ok (.done ()) => "done"
      | .ok (.lost err) => s!"lost:{errorKind err}:{errorText err}"
      | .error _ => "refused"
    Task.Async.ofIO (rec.put "connectExit" exitText)
  try
    Runtime.runFresh e caller
  finally
    try Runtime.Carriers.stop carriers
    finally Runtime.Carriers.join carriers
  resolveMarkerWorker e rec
  Rec.emit rec "PS2"
    ["ownerTid", "ownerWorker", "markerTid", "markerWorker", "targetResult", "targetTid",
     "controlResult", "controlTid", "connectExit"]
  return 0

private def runPS3 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let rec ← Rec.new [
    ("case", "PS3"), ("ownerTid", "none"), ("ownerWorker", "none"), ("markerTid", "none"),
    ("markerWorker", "none"), ("targetResult", "none"), ("targetTid", "none"),
    ("controlResult", "none"), ("controlTid", "none"), ("entrySettlement", "none")]
  let carriers ← Runtime.startCarriersFrom e 1 1
  let caller : AsyncUnit := do
    let started ← Runtime.Pinned.start e (spawnScenarioBody e rec)
    match started with
    | .error ref =>
        Task.Async.ofIO (rec.put "entrySettlement" s!"refused:{repr ref}")
    | .ok h =>
        let s ← Runtime.PinnedEntry.await h
        let tag := match s with
          | .completed _ => "completed"
          | .failed err => s!"failed:{errorKind err}:{errorText err}"
          | .cancelled err => s!"cancelled:{errorKind err}:{errorText err}"
          | .laneStopped => "laneStopped"
        Task.Async.ofIO (rec.put "entrySettlement" tag)
  try
    Runtime.runFresh e caller
  finally
    try Runtime.Carriers.stop carriers
    finally Runtime.Carriers.join carriers
  resolveMarkerWorker e rec
  Rec.emit rec "PS3"
    ["ownerTid", "ownerWorker", "markerTid", "markerWorker", "targetResult", "targetTid",
     "controlResult", "controlTid", "entrySettlement"]
  return 0

/-- The public owner escape: run one arbitrary IO action on the connection's owner through
`PinnedConn.awaitLeaf`, the only caller-facing way to do IO inside a pinned step. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private def runPS4 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let rec ← Rec.new [
    ("case", "PS4"), ("controlResult", "none"), ("closedCause", "none"),
    ("postStopSpawn", "none"), ("postStopKind", "none"), ("postStopMessage", "none")]
  let armedEv ← Event.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    -- Same-run affirmative detector control: while the owner admits work, spawn and await succeed.
    let controlAttempt : Runtime.Pinned (Except IO.Error Nat) := do
      let child ← Runtime.Pinned.spawn (Runtime.Pinned.ret (7 : Nat))
      let v ← Runtime.Pinned.await child
      pure (.ok v)
    let controlRes ← Runtime.Pinned.handle controlAttempt
      (fun err => pure (.error err))
    match controlRes with
    | .ok v => ownerIO pc (rec.put "controlResult" s!"ok:{v}")
    | .error err =>
        ownerIO pc (rec.put "controlResult"
          s!"error:{errorKind err}:{errorText err}")
    -- Park an awaited leaf that never resumes; an off-lane task stops the executor, closing admission
    -- and settling the leaf during the drain so this body continues with admission closed.
    let closedCatch ← Runtime.Pinned.handle
      (do
        let r ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _resume => do
          Event.signal armedEv
          pure ())
        match r with
        | .value _ => pure "value"
        | .error err => pure s!"leafError:{errorKind err}:{errorText err}"
        | .abort err => pure s!"leafAbort:{errorKind err}:{errorText err}")
      (fun err => pure s!"caught:{errorKind err}:{errorText err}")
    ownerIO pc (rec.put "closedCause" closedCatch)
    let postAttempt : Runtime.Pinned String := do
      let child ← Runtime.Pinned.spawn (Runtime.Pinned.ret (9 : Nat))
      let awaitRes ← Runtime.Pinned.handle
        (do let v ← Runtime.Pinned.await child; pure s!"awaited:{v}")
        (fun err => pure s!"awaitError:{errorKind err}:{errorText err}")
      pure s!"spawnReturned:{awaitRes}"
    let postRes ← Runtime.Pinned.handle postAttempt
      (fun err => pure s!"spawnError:{errorKind err}:{errorText err}")
    ownerIO pc (do
      let kind :=
        if postRes.startsWith "spawnError:userError:" then "userError"
        else if postRes.startsWith "spawnError:" then "other"
        else "value"
      rec.put "postStopKind" kind
      rec.put "postStopMessage" postRes
      rec.put "postStopSpawn" (if postRes.startsWith "spawnError:" then "error" else "returned"))
  let (port, serverTask) ← startGroupRoute e 1 body
  let stopper ← IO.asTask (do
      Event.wait armedEv
      Sched.Executor.stop e) _root_.Task.Priority.dedicated
  peerConnectOk port
  let _ ← IO.wait stopper
  match ← IO.wait serverTask with
  | .ok () => pure ()
  | .error err =>
      throw (IO.userError s!"pinned-spawn-first-step: group route task failed: {errorText err}")
  Rec.emit rec "PS4"
    ["controlResult", "closedCause", "postStopSpawn", "postStopKind", "postStopMessage"]
  return 0

end PinnedSpawnFirstStepContract

open PinnedSpawnFirstStepContract in
public def main (args : List String) : IO UInt32 := do
  match args with
  | ["PS1"] => runPS1
  | ["PS2"] => runPS2
  | ["PS3"] => runPS3
  | ["PS4"] => runPS4
  | _ =>
      IO.eprintln "usage: pinned-spawn-first-step-contract PS1|PS2|PS3|PS4"
      return 2
