module

import LeanIn

/-!
# Proxy owner readiness contract driver

Standalone linked driver for `tests/proxy-owner-readiness-contract.md`. Compiled from stdin by
`tests/proxy-owner-readiness-contract.sh`, linked through the built tree's archives, and printing the header
`proxy-owner-readiness-contract driver` plus one record or setup marker for POR1–POR9.
-/

open LeanIn
open LeanIn.Net
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff
open LeanIn.Runtime.LaneHandoff.MpscControl
open LeanIn.Sched
open LeanIn.Task

namespace ProxyOwnerReadinessContract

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

private inductive ArmResult where
  | sock (r : Except LeanIn.Net.Error Runtime.PinnedConnEvent)
  | mail (r : OwnerReady)
  | cellv (s : String)
  | timer
  | deadline

private def armResultText : ArmResult → String
  | .sock (.ok ev) =>
      match ev with
      | .readable b => s!"socket:readable:{hexBytes b}:{b.size}"
      | .peerClose => "socket:peerClose"
      | .peerReset => "socket:peerReset"
  | .sock (.error e) => s!"socket:error:{netKind e}"
  | .mail r => s!"mail:{readyText r}"
  | .cellv s => s!"cell:{s}"
  | .timer => "timer"
  | .deadline => "deadline"

private def selectText : Except OwnerArmRefusal ArmResult → String
  | .ok a => s!"ok:{armResultText a}"
  | .error e => s!"err:{refusalText e}"

private def eventKind : Runtime.PinnedConnEvent → String
  | .readable _ => "readable"
  | .peerClose => "peerClose"
  | .peerReset => "peerReset"

private def evKind : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String
  | .ok ev => eventKind ev
  | .error e => s!"error:{netKind e}"

private def evHex : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String
  | .ok (.readable b) => hexBytes b
  | _ => "none"

private def evLen : Except LeanIn.Net.Error Runtime.PinnedConnEvent → Nat
  | .ok (.readable b) => b.size
  | _ => 0

private def evErrKind : Except LeanIn.Net.Error Runtime.PinnedConnEvent → String
  | .ok _ => "none"
  | .error e => netKind e

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"

private def connExit : Except Runtime.Io.ConnectFailure (Runtime.PinnedBodyExit Unit) → String
  | .ok (.done ()) => "done"
  | .ok (.lost e) => s!"lost:{errorKind e}"
  | .error _ => "refused"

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
  | none => throw (IO.userError s!"proxy-owner-readiness-contract: record field {k} is undeclared")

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

private def putState (r : Rec) (p : String) (st : Runtime.PinnedConnState) : IO Unit := do
  r.put (p ++ "Closed") (boolText st.closed)
  r.put (p ++ "WriteShutdown") (boolText st.writeShutdown)
  r.put (p ++ "PeerClosed") (boolText st.peerClosed)
  r.put (p ++ "PeerReset") (boolText st.peerReset)

private def recordEv (r : Rec) (p : String) (res : Except LeanIn.Net.Error Runtime.PinnedConnEvent) :
    IO Unit := do
  r.put (p ++ "Event") (evKind res)
  r.put (p ++ "Hex") (evHex res)
  r.put (p ++ "Len") (natText (evLen res))
  r.put (p ++ "ErrKind") (evErrKind res)

private def aIO {α : Type} (act : IO α) : Task.Async α := Task.Async.ofIO act

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (liftM act))

private def eAsync {α : Type} (a : Task.Async α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync a

private def netCapture {α : Type} (a : Task.EAsync LeanIn.Net.Error α) :
    Task.Async (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def armCapture {α : Type} (a : Task.EAsync OwnerArmRefusal α) :
    Task.EAsync IO.Error (Except OwnerArmRefusal α) :=
  Task.EAsync.ofAsync ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

private def asAsync {ε α : Type} (a : Task.EAsync ε α) : Task.Async (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k r ctx') ctx⟩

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

-- POR1
private def por1Keys : List String := [
  "aExit",
  "aPreClosed", "aPreWriteShutdown", "aPrePeerClosed", "aPrePeerReset",
  "aEvent", "aHex", "aLen", "aErrKind",
  "aPostClosed", "aPostWriteShutdown", "aPostPeerClosed", "aPostPeerReset"]

private def runPOR1 (port : UInt16) (_workDir : String) : IO UInt32 := do
  let r ← Rec.new por1Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "aPre" stPre)
    let readBody : Runtime.PinnedConn → Task.EAsync IO.Error Unit := fun pc' => do
      let ev ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "a" ev)
    let _ ← (Runtime.PinnedConn.route pc).run readBody
    let stPost ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "aPost" stPost)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e addr body
    eIO (r.put "aExit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR1" por1Keys)
  return 0

-- POR2
private def por2Keys : List String := [
  "bExit",
  "bPreClosed", "bPreWriteShutdown", "bPrePeerClosed", "bPrePeerReset",
  "b1Event", "b1Hex", "b1Len", "b1ErrKind",
  "b2Event", "b2Hex", "b2Len", "b2ErrKind",
  "b3Event", "b3Hex", "b3Len", "b3ErrKind",
  "bPostClosed", "bPostWriteShutdown", "bPostPeerClosed", "bPostPeerReset"]

private def runPOR2 (port : UInt16) (_workDir : String) : IO UInt32 := do
  let r ← Rec.new por2Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "bPre" stPre)
    let readBody : Runtime.PinnedConn → Task.EAsync IO.Error Unit := fun pc' => do
      let ev1 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "b1" ev1)
      let ev2 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "b2" ev2)
      let ev3 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "b3" ev3)
    let _ ← (Runtime.PinnedConn.route pc).run readBody
    let stPost ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "bPost" stPost)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e addr body
    eIO (r.put "bExit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR2" por2Keys)
  return 0

-- POR3
private def por3Keys : List String := [
  "rExit",
  "rPreClosed", "rPreWriteShutdown", "rPrePeerClosed", "rPrePeerReset",
  "rEvent", "rHex", "rLen", "rErrKind",
  "rPostClosed", "rPostWriteShutdown", "rPostPeerClosed", "rPostPeerReset",
  "cleanExit",
  "cleanPreClosed", "cleanPreWriteShutdown", "cleanPrePeerClosed", "cleanPrePeerReset",
  "clean1Event", "clean1Hex", "clean1Len", "clean1ErrKind",
  "clean2Event", "clean2Hex", "clean2Len", "clean2ErrKind",
  "cleanPostClosed", "cleanPostWriteShutdown", "cleanPostPeerClosed", "cleanPostPeerReset"]

private def runPOR3 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new por3Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let resetBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "rPre" stPre)
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "arm")
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "r" ev))
    let stPost ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "rPost" stPost)
    pure (.ok ())
  let cleanBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "cleanPre" stPre)
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev1 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "clean1" ev1)
      let ev2 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "clean2" ev2))
    let stPost ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "cleanPost" stPost)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res1 ← connectCapture e addr resetBody
    eIO (r.put "rExit" (connExit res1))
    let res2 ← connectCapture e addr cleanBody
    eIO (r.put "cleanExit" (connExit res2))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR3" por3Keys)
  return 0

-- POR4
private def por4Keys : List String := [
  "aExit",
  "preClosed", "preWriteShutdown", "prePeerClosed", "prePeerReset",
  "shut1", "after1Closed", "after1WriteShutdown", "after1PeerClosed", "after1PeerReset",
  "shut2", "after2Closed", "after2WriteShutdown", "after2PeerClosed", "after2PeerReset",
  "ev1Event", "ev1Hex", "ev1Len", "ev1ErrKind",
  "ev2Event", "ev2Hex", "ev2Len", "ev2ErrKind",
  "finalClosed", "finalWriteShutdown", "finalPeerClosed", "finalPeerReset",
  "ctrlExit",
  "ctrlPreClosed", "ctrlPreWriteShutdown", "ctrlPrePeerClosed", "ctrlPrePeerReset",
  "ctrlClose", "ctrlShut",
  "ctrlPostClosed", "ctrlPostWriteShutdown", "ctrlPostPeerClosed", "ctrlPostPeerReset"]

private def runPOR4 (port : UInt16) (_workDir : String) : IO UInt32 := do
  let r ← Rec.new por4Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let mainBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "pre" stPre)
    let shut1 ← Runtime.Pinned.handle
      (do Runtime.PinnedConn.shutdown pc; pure "ok")
      (fun e => pure s!"error:{errorKind e}")
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "shut1" shut1)
    let st1 ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "after1" st1)
    let shut2 ← Runtime.Pinned.handle
      (do Runtime.PinnedConn.shutdown pc; pure "ok")
      (fun e => pure s!"error:{errorKind e}")
    Runtime.PinnedConn.liftIO (α := Unit) (r.put "shut2" shut2)
    let st2 ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "after2" st2)
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev1 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "ev1" ev1)
      let ev2 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "ev2" ev2))
    let stF ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "final" stF)
    pure (.ok ())
  let ctrlBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "ctrlPre" stPre)
    let closeRes ← Runtime.Pinned.handle
      (do Runtime.PinnedConn.close pc; pure "ok")
      (fun e => pure s!"error:{errorKind e}")
    let shutRes ← Runtime.Pinned.handle
      (do Runtime.PinnedConn.shutdown pc; pure "ok")
      (fun e => pure s!"error:{errorKind e}")
    let stPost ← Runtime.PinnedConn.state pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      r.put "ctrlClose" closeRes
      r.put "ctrlShut" shutRes
      putState r "ctrlPost" stPost
      resume (.value ()))
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res1 ← connectCapture e addr mainBody
    eIO (r.put "aExit" (connExit res1))
    let res2 ← connectCapture e addr ctrlBody
    eIO (r.put "ctrlExit" (connExit res2))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR4" por4Keys)
  return 0

-- POR5
private def por5Keys : List String := [
  "aPreSockWc", "aPreMailWc", "aPreCellWc", "aPrePend",
  "aWinner", "aOwnerWorker", "aTokenSame", "aCont", "aSocketWc", "aMailWc", "aPend", "aExit",
  "bPreSockWc", "bPreMailWc", "bPreCellWc", "bPrePend",
  "bWinner", "bOwnerWorker", "bTokenSame", "bCont", "bSocketWc", "bMailWc", "bPend",
  "bOfferC", "bOfferD", "bDrainC", "bDrainD", "bDrainCtl", "bDrainData", "bExit",
  "cPreSockWc", "cPreMailWc", "cPreCellWc", "cPrePend",
  "cWinner", "cOwnerWorker", "cTokenSame", "cCont", "cSocketWc", "cMailWc", "cPend", "cExit",
  "dWinner", "dOwnerWorker", "dTokenSame", "dCont", "dSocketWc", "dPend", "dExit"]

private def por5Episode (e : Runtime.Executor 256) (pc : Runtime.PinnedConn) (r : Rec)
    (p : String) (mode : String) (workDir : String) (hc : Runtime.HarnessClock) :
    Task.EAsync IO.Error Unit := do
  let (q, reg) ← makeWakeQueue e
  let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
    netCapture (Runtime.PinnedConn.readEvent pc (64 : UInt64))
  let sRead ← needSlot (← armCapture (Runtime.Submitted.start readOp))
  let sMail ← needSlot (← armCapture (Runtime.Submitted.start (Mpsc.awaitOwner q)))
  let cell ←
    if mode == "cellTimer" then
      eIO (Task.Join.resolved (α := String) "promise-value")
    else
      eIO (Task.Join.new : IO (Task.Join String))
  let armRead : Except LeanIn.Net.Error Runtime.PinnedConnEvent → ArmResult :=
    fun res => ArmResult.sock res
  let armMail : OwnerReady → ArmResult := fun ready => ArmResult.mail ready
  let armCell : String → ArmResult := fun s => ArmResult.cellv s
  let armedJoin ← eIO (Task.Join.new : IO (Task.Join Unit))
  let baseClock := Runtime.HarnessClock.clock hc
  let clock : Runtime.Clock :=
    { baseClock with
      scheduleCancel := fun d cancel fire onCancel => do
        let retire ← baseClock.scheduleCancel d cancel fire onCancel
        if mode != "cellTimer" then
          let _ ← Task.Join.resolveFirst? armedJoin (ownerLanePush e 0) ()
        pure retire }
  let primary : Runtime.SelectArm ArmResult :=
    match mode with
    | "mail" => Runtime.SelectArm.submitted sMail armMail
    | "cell" => Runtime.SelectArm.cell cell armCell
    | "cellTimer" => Runtime.SelectArm.cell cell armCell
    | _ => Runtime.SelectArm.submitted sRead armRead
  let arms : List (Runtime.SelectArm ArmResult) :=
    match mode with
    | "mail" =>
        [Runtime.SelectArm.submitted sRead armRead,
         Runtime.SelectArm.cell cell armCell,
         Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer]
    | "cell" =>
        [Runtime.SelectArm.submitted sRead armRead,
         Runtime.SelectArm.submitted sMail armMail,
         Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer]
    | "cellTimer" =>
        [Runtime.SelectArm.submitted sRead armRead,
         Runtime.SelectArm.submitted sMail armMail,
         Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer]
    | _ =>
        [Runtime.SelectArm.submitted sMail armMail,
         Runtime.SelectArm.cell cell armCell,
         Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer]
  let contCell ← eIO (Std.Mutex.new (0 : Nat))
  let workerCell ← eIO (Std.Mutex.new (999 : Nat))
  let sameCell ← eIO (Std.Mutex.new false)
  let child ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
    let res ← asAsync (Runtime.selectOwner primary arms)
    let lane? ← Task.Async.currentOwnerLane?
    let w := match lane? with | some (_, i) => i | none => 999
    let same := match lane? with
      | some (t, _) => Sched.Executor.OwnerToken.same t (Sched.Executor.ownerToken e)
      | none => false
    let _ ← aIO (workerCell.atomically do set w)
    let _ ← aIO (sameCell.atomically do set same)
    let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
    pure res))
  if mode != "cellTimer" then
    let _ ← eAsync (joinAwait armedJoin)
  let preWcRead ← eIO (Runtime.Submitted.waiterCount sRead)
  let preWcMail ← eIO (Runtime.Submitted.waiterCount sMail)
  let preWcCell ← eIO (Task.Join.waiterCount cell)
  let prePend ← eIO (Runtime.HarnessClock.pending hc)
  let mut offerC := "none"
  let mut offerD := "none"
  match mode with
  | "socket" => eIO (touchMarker workDir (p ++ "_go"))
  | "mail" =>
      let oc ← eBase (Mpsc.tryOfferControl q (101 : Nat))
      let od ← eBase (Mpsc.tryOffer q (201 : Nat))
      offerC := offerText oc
      offerD := offerText od
  | "cell" => resolveJoin cell "promise-value"
  | _ => pure ()
  let selRes ← eAsync (Task.Async.await child)
  let ownerWorker ← eIO (show IO Nat from workerCell.atomically do get)
  let tokenSame ← eIO (show IO Bool from sameCell.atomically do get)
  let contN ← eIO (show IO Nat from contCell.atomically do get)
  let wcRead ← eIO (Runtime.Submitted.waiterCount sRead)
  let wcMail ← eIO (Runtime.Submitted.waiterCount sMail)
  let pend ← eIO (Runtime.HarnessClock.pending hc)
  let mut drainCtl := "0"
  let mut drainData := "0"
  let mut drainCtlVal := "none"
  let mut drainDataVal := "none"
  if mode == "mail" then
    let tr ← eIO (MpscControl.turn (γ := Nat) (α := Nat) q 8 8 true)
    let _ ← eBase (Mpsc.settleInFlight q (tr.control.length + tr.data.length))
    drainCtl := natText tr.control.length
    drainData := natText tr.data.length
    drainCtlVal := match tr.control with
      | [v] => natText v
      | _ => "other"
    drainDataVal := match tr.data with
      | [v] => natText v
      | _ => "other"
  eIO do
    if mode != "cellTimer" then
      r.put (p ++ "PreSockWc") (natText preWcRead)
      r.put (p ++ "PreMailWc") (natText preWcMail)
      r.put (p ++ "PreCellWc") (natText preWcCell)
      r.put (p ++ "PrePend") (natText prePend)
    r.put (p ++ "Winner") (selectText selRes)
    r.put (p ++ "OwnerWorker") (natText ownerWorker)
    r.put (p ++ "TokenSame") (boolText tokenSame)
    r.put (p ++ "Cont") (natText contN)
    r.put (p ++ "SocketWc") (natText wcRead)
    r.put (p ++ "MailWc") (natText wcMail)
    r.put (p ++ "Pend") (natText pend)
    if mode == "mail" then
      r.put (p ++ "OfferC") offerC
      r.put (p ++ "OfferD") offerD
      r.put (p ++ "DrainC") drainCtl
      r.put (p ++ "DrainD") drainData
      r.put (p ++ "DrainCtl") drainCtlVal
      r.put (p ++ "DrainData") drainDataVal
  cleanupQueue q reg

private def runPOR5 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new por5Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let hc ← Runtime.HarnessClock.new
  let addr := Runtime.loopback port
  let mkBody (p : String) (mode : String) :
      Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run
      (fun pc' => por5Episode e pc' r p mode workDir hc)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let resA ← connectCapture e addr (mkBody "a" "socket")
    eIO (r.put "aExit" (connExit resA))
    let resB ← connectCapture e addr (mkBody "b" "mail")
    eIO (r.put "bExit" (connExit resB))
    let resC ← connectCapture e addr (mkBody "c" "cell")
    eIO (r.put "cExit" (connExit resC))
    let resD ← connectCapture e addr (mkBody "d" "cellTimer")
    eIO (r.put "dExit" (connExit resD))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR5" por5Keys)
  return 0

-- POR6
private def por6Keys : List String := [
  "prePend", "preWcSock", "preWcMail", "preArmed",
  "pExit", "pAdvanced", "pWinner", "pCont", "pPendPost", "pSocketWcPost", "pMailWcPost",
  "pRearmSocket", "pRearmSocketWc", "pRearmSocketTake",
  "pOfferC", "pOfferD", "pRearmMail", "pRearmMailTake",
  "pDrainC", "pDrainD", "pDrainCtl", "pDrainData", "pTakeReadAfter", "pTakeMailAfter"]

private def runPOR6 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new por6Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let hc ← eIO Runtime.HarnessClock.new
      let baseClock := Runtime.HarnessClock.clock hc
      let armedJoin ← eIO (Task.Join.new : IO (Task.Join Unit))
      let clock : Runtime.Clock :=
        { baseClock with
          scheduleCancel := fun d cancel fire onCancel => do
            let retire ← baseClock.scheduleCancel d cancel fire onCancel
            let _ ← Task.Join.resolveFirst? armedJoin (ownerLanePush e 0) ()
            pure retire }
      let (q, reg) ← makeWakeQueue e
      let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
        netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64))
      let sRead ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      let sMail ← needSlot (← armCapture (Runtime.Submitted.start (Mpsc.awaitOwner q)))
      let armRead : Except LeanIn.Net.Error Runtime.PinnedConnEvent → ArmResult :=
        fun res => ArmResult.sock res
      let armMail : OwnerReady → ArmResult := fun ready => ArmResult.mail ready
      let contCell ← eIO (Std.Mutex.new (0 : Nat))
      let child ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
        let res ← asAsync (Runtime.selectOwner
          (Runtime.SelectArm.submitted sRead armRead)
          [Runtime.SelectArm.submitted sMail armMail,
           Runtime.SelectArm.timer clock (5 : Std.Time.Millisecond.Offset) ArmResult.timer])
        let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
        pure res))
      let _ ← eAsync (joinAwait armedJoin)
      let prePend ← eIO (Runtime.HarnessClock.pending hc)
      let preWcSock ← eIO (Runtime.Submitted.waiterCount sRead)
      let preWcMail ← eIO (Runtime.Submitted.waiterCount sMail)
      let preArmed ← eBase (Mpsc.ownerArmed q)
      let adv ← eIO (Runtime.HarnessClock.advance hc)
      let advText := if adv then "yes" else "no"
      let selRes ← eAsync (Task.Async.await child)
      let pCont ← eIO (show IO Nat from contCell.atomically do get)
      let pEndPend ← eIO (Runtime.HarnessClock.pending hc)
      let pEndWcRead ← eIO (Runtime.Submitted.waiterCount sRead)
      let pEndWcMail ← eIO (Runtime.Submitted.waiterCount sMail)
      eIO (touchMarker workDir "go_send")
      let rearmRead ← armCapture (Runtime.selectOwner
        (Runtime.SelectArm.submitted sRead armRead) [])
      let rearmWc ← eIO (Runtime.Submitted.waiterCount sRead)
      let takeRead ← eIO (Runtime.Submitted.take? sRead)
      let offerC ← eBase (Mpsc.tryOfferControl q (301 : Nat))
      let offerD ← eBase (Mpsc.tryOffer q (201 : Nat))
      let rearmMail ← armCapture (Runtime.selectOwner
        (Runtime.SelectArm.submitted sMail armMail) [])
      let takeMail ← eIO (Runtime.Submitted.take? sMail)
      let takeReadAfter ← eIO (Runtime.Submitted.take? sRead)
      let takeMailAfter ← eIO (Runtime.Submitted.take? sMail)
      let tr ← eIO (MpscControl.turn (γ := Nat) (α := Nat) q 8 8 true)
      let _ ← eBase (Mpsc.settleInFlight q (tr.control.length + tr.data.length))
      let drainCtl := match tr.control with | [v] => natText v | _ => "other"
      let drainData := match tr.data with | [v] => natText v | _ => "other"
      eIO do
        r.put "prePend" (natText prePend)
        r.put "preWcSock" (natText preWcSock)
        r.put "preWcMail" (natText preWcMail)
        r.put "preArmed" (boolText preArmed)
        r.put "pAdvanced" advText
        r.put "pWinner" (selectText selRes)
        r.put "pCont" (natText pCont)
        r.put "pPendPost" (natText pEndPend)
        r.put "pSocketWcPost" (natText pEndWcRead)
        r.put "pMailWcPost" (natText pEndWcMail)
        r.put "pRearmSocket" (selectText rearmRead)
        r.put "pRearmSocketWc" (natText rearmWc)
        r.put "pRearmSocketTake" (optText (fun _ => "some") takeRead)
        r.put "pOfferC" (offerText offerC)
        r.put "pOfferD" (offerText offerD)
        r.put "pRearmMail" (selectText rearmMail)
        r.put "pRearmMailTake" (optText (fun _ => "some") takeMail)
        r.put "pDrainC" (natText tr.control.length)
        r.put "pDrainD" (natText tr.data.length)
        r.put "pDrainCtl" drainCtl
        r.put "pDrainData" drainData
        r.put "pTakeReadAfter" (optText (fun _ => "some") takeReadAfter)
        r.put "pTakeMailAfter" (optText (fun _ => "some") takeMailAfter)
      cleanupQueue q reg)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e addr body
    eIO (r.put "pExit" (connExit res))
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR6" por6Keys)
  return 0

-- POR7
private def por7Keys : List String := [
  "aExit", "aPreClosed", "aPreWc", "aPrePend", "aWinner", "aCont", "aWc", "aPend", "aTake", "aPostClosed",
  "bExit", "bPre", "bEvent", "bCont", "bPostClosed", "bPostPeerClosed", "bPostPeerReset",
  "cExit", "cPre", "cEvent", "cCont",
  "dExit", "dCancelResult", "dPreWc", "dPrePend", "dCont", "dWc", "dPend", "dRearm", "dRearmWc", "dRearmTake"]

private def por7A (e : Runtime.Executor 256) (port : UInt16) (r : Rec)
    (hc : Runtime.HarnessClock) : Task.EAsync IO.Error String := do
  let addr := Runtime.loopback port
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let stPre ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "aPre" stPre)
    let closeGo ← Runtime.PinnedConn.liftIO (α := Gate) Gate.new
    let armedJoin ← Runtime.PinnedConn.liftIO (α := Task.Join Unit)
      (Task.Join.new : IO (Task.Join Unit))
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
      let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
        netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64))
      let slot ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      let armRead : Except LeanIn.Net.Error Runtime.PinnedConnEvent → ArmResult :=
        fun res => ArmResult.sock res
      let contCell ← eIO (Std.Mutex.new (0 : Nat))
      let child ← eAsync (Task.Async.spawn (show Task.Async (Except OwnerArmRefusal ArmResult) from do
        let res ← asAsync (Runtime.selectOwner
          (Runtime.SelectArm.submitted slot armRead)
          [Runtime.SelectArm.timer clock (100000 : Std.Time.Millisecond.Offset) ArmResult.timer])
        let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
        pure res))
      let _ ← eAsync (joinAwait armedJoin)
      let preWc ← eIO (Runtime.Submitted.waiterCount slot)
      let prePend ← eIO (Runtime.HarnessClock.pending hc)
      eIO (Gate.signal closeGo)
      let selRes ← eAsync (Task.Async.await child)
      let contN ← eIO (show IO Nat from contCell.atomically do get)
      let wc ← eIO (Runtime.Submitted.waiterCount slot)
      let pend ← eIO (Runtime.HarnessClock.pending hc)
      let take ← eIO (Runtime.Submitted.take? slot)
      eIO do
        r.put "aPreWc" (natText preWc)
        r.put "aPrePend" (natText prePend)
        r.put "aWinner" (selectText selRes)
        r.put "aCont" (natText contN)
        r.put "aWc" (natText wc)
        r.put "aPend" (natText pend)
        r.put "aTake" (optText (fun _ => "some") take))
    let stPost ← Runtime.PinnedConn.state pc
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      putState r "aPost" stPost
      resume (.value ()))
    pure (.ok ())
  let res ← connectCapture e addr body
  pure (connExit res)

private def por7B (e : Runtime.Executor 256) (port : UInt16) (r : Rec) : Task.EAsync IO.Error String := do
  let addr := Runtime.loopback port
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let armedGate ← Runtime.PinnedConn.liftIO (α := Gate) Gate.new
    let cancelCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex (Option Task.Cancel)) (Std.Mutex.new none)
    let outcomeCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex String) (Std.Mutex.new "none")
    let contCell ← Runtime.PinnedConn.liftIO (α := Std.Mutex Nat) (Std.Mutex.new 0)
    let extTask ← Runtime.PinnedConn.liftIO (α := _root_.Task (Except IO.Error Unit))
      (IO.asTask (do
        Gate.wait armedGate
        let cancel? ← cancelCell.atomically do pure (← get)
        match cancel? with
        | some cancel =>
            let dummy ← (Task.Join.new : IO (Task.Join Unit))
            let handle : Task.Task Unit := ⟨dummy, cancel⟩
            let push := Runtime.sharedPush e
            Task.Task.cancel handle push ()
            Task.Task.cancel handle push ()
        | none => pure ()) _root_.Task.Priority.dedicated)
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
        cancelCell.atomically do set (some ctx.cancel)
        (Runtime.PinnedConn.readEvent pc' (64 : UInt64)).step (fun res cctx => do
          outcomeCell.atomically do
            set (match res with
              | .ok ev => "ok:" ++ eventKind ev
              | .error er => "error:" ++ netKind er)
          contCell.atomically do modify (fun n => n + 1)
          k (.ok () : Except IO.Error Unit) cctx) ctx
        r.put "bPre" "yes"
        Gate.signal armedGate⟩ : Task.EAsync IO.Error Unit))
    let _ ← Runtime.PinnedConn.liftIO (α := Unit) (do
      let _ ← IO.wait extTask
      pure ())
    let stPost ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) do
      r.put "bEvent" (← outcomeCell.atomically do get)
      r.put "bCont" (natText (← contCell.atomically do get))
      putState r "bPost" stPost
    pure (.ok ())
  let res ← connectCapture e addr body
  pure (connExit res)

private def por7C (port : UInt16) (r : Rec) : IO String := do
  let eS : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let carriersS ← Runtime.startCarriers eS 1
  let doneS ← Gate.new
  let armedGate ← Gate.new
  let contCell ← Std.Mutex.new (0 : Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' =>
      (⟨fun k ctx => do
        (Runtime.PinnedConn.readEvent pc' (64 : UInt64)).step (fun res cctx => do
          let out := match res with
            | .ok ev => "ok:" ++ eventKind ev
            | .error er => "error:" ++ netKind er
          let n ← contCell.atomically do
            let n ← get
            set (n + 1)
            pure (n + 1)
          r.put "cEvent" out
          r.put "cCont" (natText n)
          r.put "cExit" "done"
          Gate.signal doneS
          k (.ok () : Except IO.Error Unit) cctx) ctx
        r.put "cPre" "yes"
        Gate.signal armedGate⟩ : Task.EAsync IO.Error Unit))
    pure (.ok ())
  let helper : Task.EAsync IO.Error Unit := do
    try
      let _ ← connectCapture eS (Runtime.loopback port) body
      pure ()
    catch err =>
      eIO do
        r.put "cEvent" ("setup:" ++ errorText err)
        r.put "cCont" "0"
        r.put "cExit" "done"
        Gate.signal armedGate
        Gate.signal doneS
  let _ ← Runtime.Spawn.spawnCallerLane eS helper
  Gate.wait armedGate
  let stopTask ← IO.asTask (do Sched.Executor.stop eS; pure ()) _root_.Task.Priority.dedicated
  Gate.wait doneS
  let _ ← IO.wait stopTask
  try
    Runtime.Carriers.stop carriersS
    Runtime.Carriers.join carriersS
  catch _ => pure ()
  pure "done"

private def por7D (e : Runtime.Executor 256) (port : UInt16) (r : Rec) (workDir : String)
    (hc : Runtime.HarnessClock) : Task.EAsync IO.Error String := do
  let addr := Runtime.loopback port
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let base := Runtime.HarnessClock.clock hc
      let armedJoin ← eIO (Task.Join.new : IO (Task.Join Unit))
      let clock : Runtime.Clock :=
        { base with
          scheduleCancel := fun d cancel fire onCancel => do
            let retire ← base.scheduleCancel d cancel fire onCancel
            let _ ← Task.Join.resolveFirst? armedJoin (ownerLanePush e 0) ()
            pure retire }
      let readOp : Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) :=
        netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64))
      let slot ← needSlot (← armCapture (Runtime.Submitted.start readOp))
      let armRead : Except LeanIn.Net.Error Runtime.PinnedConnEvent → ArmResult :=
        fun res => ArmResult.sock res
      let contCell ← eIO (Std.Mutex.new (0 : Nat))
      let child ← eAsync (Task.Async.spawn (show Task.Async String from do
        let selRes ← asAsync (Runtime.selectOwner
          (Runtime.SelectArm.submitted slot armRead)
          [Runtime.SelectArm.timer clock (50 : Std.Time.Millisecond.Offset) ArmResult.timer])
        let _ ← aIO (contCell.atomically do modify (fun n => n + 1))
        pure (match selRes with
          | .ok a => "ok:" ++ armResultText a
          | .error er => "err:" ++ refusalText er)))
      let _ ← eAsync (joinAwait armedJoin)
      let preWc ← eIO (Runtime.Submitted.waiterCount slot)
      let prePend ← eIO (Runtime.HarnessClock.pending hc)
      let push ← eAsync Task.Async.push
      eIO (Task.Task.cancel child push "cancelled")
      let childResult ← eAsync (Task.Async.await child)
      let contN ← eIO (show IO Nat from contCell.atomically do get)
      let wc ← eIO (Runtime.Submitted.waiterCount slot)
      let pend ← eIO (Runtime.HarnessClock.pending hc)
      eIO (touchMarker workDir "d_go")
      let rearm ← armCapture (Runtime.selectOwner
        (Runtime.SelectArm.submitted slot armRead) [])
      let rearmWc ← eIO (Runtime.Submitted.waiterCount slot)
      let rearmTake ← eIO (Runtime.Submitted.take? slot)
      eIO do
        r.put "dCancelResult" childResult
        r.put "dPreWc" (natText preWc)
        r.put "dPrePend" (natText prePend)
        r.put "dCont" (natText contN)
        r.put "dWc" (natText wc)
        r.put "dPend" (natText pend)
        r.put "dRearm" (selectText rearm)
        r.put "dRearmWc" (natText rearmWc)
        r.put "dRearmTake" (optText (fun _ => "some") rearmTake))
    pure (.ok ())
  let res ← connectCapture e addr body
  pure (connExit res)

private def runPOR7 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new por7Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let hc ← Runtime.HarnessClock.new
  let done ← Gate.new
  let actor : Task.EAsync IO.Error Unit := do
    let aExit ← try por7A e port r hc catch err => pure s!"throw:{errorText err}"
    eIO (r.put "aExit" aExit)
    let bExit ← try por7B e port r catch err => pure s!"throw:{errorText err}"
    eIO (r.put "bExit" bExit)
    let dExit ← try por7D e port r workDir hc catch err => pure s!"throw:{errorText err}"
    eIO (r.put "dExit" dExit)
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  let _ ← por7C port r
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR7" por7Keys)
  return 0

-- POR8
private def por8Keys : List String := [
  "aExit", "bExit",
  "stateRefusal", "readRefusal", "foreignSelect", "unboundStart", "unboundSelect", "sharedPushes",
  "ownerEvent", "ownerHex", "ownerLen", "ownerErrKind", "ownerTake",
  "ownerPostClosed", "ownerPostWriteShutdown", "ownerPostPeerClosed", "ownerPostPeerReset"]

private def runPOR8 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new por8Keys
  let e0 : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let e1 : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 1
  let c0 ← Runtime.startCarriers e0 1
  let c1 ← Runtime.startCarriers e1 1
  let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let slotCell ← Std.Mutex.new (none : Option (Runtime.Submitted Nat))
  let pcStored ← Gate.new
  let checksDone ← Gate.new
  let done0 ← Gate.new
  let done1 ← Gate.new
  let addr := Runtime.loopback port
  let body0 : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun _ => do
      let sRes ← armCapture (Runtime.Submitted.start (show Task.Async Nat from pure 5))
      let s ← needSlot sRes
      eIO do
        slotCell.atomically do set (some s)
        pcCell.atomically do set (some pc)
        pcStored.signal)
    let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
      let _ ← IO.asTask (do
          checksDone.wait
          resume (.value ())) _root_.Task.Priority.dedicated
      pure ())
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "owner_go")
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "owner" ev)
      let take ← eIO (do
        let s? ← slotCell.atomically do pure (← get)
        match s? with
        | some s => Runtime.Submitted.take? s
        | none => pure none)
      eIO (r.put "ownerTake" (optText natText take)))
    let st ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "ownerPost" st)
    pure (.ok ())
  let body1 : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let pc0? ← Runtime.PinnedConn.liftIO (α := Option Runtime.PinnedConn)
      (pcCell.atomically do pure (← get))
    match pc0? with
    | none => throw (.userError "POR8 setup: pc0 was not stored")
    | some pc0 =>
        let stateRes ← Runtime.Pinned.handle
          (do let _ ← Runtime.PinnedConn.state pc0; pure "ok")
          (fun e => pure s!"error:{errorKind e}:{errorText e}")
        Runtime.PinnedConn.liftIO (α := Unit) (r.put "stateRefusal" stateRes)
        let _ ← (Runtime.PinnedConn.route pc).run (fun _ => do
          let counter ← eIO (AtomicUInt64.new 0)
          let orig ← eAsync captureCtx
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
          let evOpt ← eIO (runWithCtxVal proxyCtx
            (show Task.Async (Except LeanIn.Net.Error Runtime.PinnedConnEvent) from
              Runtime.PinnedConn.readEvent pc0 (64 : UInt64)))
          match evOpt with
          | some evRes =>
              eIO (r.put "readRefusal" (match evRes with
                | .ok ev => "ok:" ++ eventKind ev
                | .error er => s!"error:{netKind er}:{netText er}"))
          | none => eIO (r.put "readRefusal" "parked")
          let slot0? ← eIO (slotCell.atomically do pure (← get))
          let selOpt ← eIO (runWithCtxVal proxyCtx
            (show Task.Async (Except OwnerArmRefusal String) from
              match slot0? with
              | some slot0 =>
                  Runtime.selectOwner (Runtime.SelectArm.submitted slot0 (fun n => s!"v:{n}")) []
              | none => pure (.error (.noOwnerCapability "selectOwner"))))
          match selOpt with
          | some (.ok v) => eIO (r.put "foreignSelect" ("ok:" ++ v))
          | some (.error er) => eIO (r.put "foreignSelect" ("err:" ++ refusalText er))
          | none => eIO (r.put "foreignSelect" "parked")
          let cancel ← eIO Task.Cancel.new
          let unboundCtx := Task.Ctx.unbound cancel (wrapPush (Runtime.sharedPush e1))
          let unboundStart ← eIO (runWithCtxVal unboundCtx
            (show Task.Async (Except OwnerArmRefusal (Runtime.Submitted Nat)) from
              Runtime.Submitted.start (show Task.Async Nat from pure 10)))
          eIO (r.put "unboundStart" (match unboundStart with
            | some (.ok _) => "ok"
            | some (.error er) => "err:" ++ refusalText er
            | none => "parked"))
          let unboundSelect ← eIO (runWithCtxVal unboundCtx
            (show Task.Async (Except OwnerArmRefusal String) from
              match slot0? with
              | some slot0 =>
                  Runtime.selectOwner (Runtime.SelectArm.submitted slot0 (fun n => s!"v:{n}")) []
              | none => pure (.error (.noOwnerCapability "selectOwner"))))
          eIO (r.put "unboundSelect" (match unboundSelect with
            | some (.ok v) => "ok:" ++ v
            | some (.error er) => "err:" ++ refusalText er
            | none => "parked"))
          let pushes ← eBase (AtomicUInt64.loadAcquire counter)
          eIO (r.put "sharedPushes" (natText pushes.toNat)))
        Runtime.PinnedConn.liftIO (α := Unit) checksDone.signal
        pure (.ok ())
  let actor0 : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e0 addr body0
    eIO (r.put "aExit" (connExit res))
    eIO done0.signal
  let _ ← Runtime.Spawn.spawnCallerLane e0 actor0
  pcStored.wait
  let actor1 : Task.EAsync IO.Error Unit := do
    let res ← connectCapture e1 addr body1
    eIO (r.put "bExit" (connExit res))
    eIO done1.signal
  let _ ← Runtime.Spawn.spawnCallerLane e1 actor1
  done1.wait
  done0.wait
  try
    Runtime.Carriers.stop c0
    Runtime.Carriers.join c0
  catch _ => pure ()
  try
    Runtime.Carriers.stop c1
    Runtime.Carriers.join c1
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR8" por8Keys)
  return 0

-- POR9
private def por9Keys : List String := [
  "dExit", "dEvent", "dHex", "dLen", "dErrKind",
  "dPostClosed", "dPostWriteShutdown", "dPostPeerClosed", "dPostPeerReset",
  "eExit", "e1Event", "e1Hex", "e1Len", "e1ErrKind", "e2Event", "e2Hex", "e2Len", "e2ErrKind",
  "ePostClosed", "ePostWriteShutdown", "ePostPeerClosed", "ePostPeerReset",
  "rExit", "rEvent", "rHex", "rLen", "rErrKind",
  "rPostClosed", "rPostWriteShutdown", "rPostPeerClosed", "rPostPeerReset",
  "pUnbound", "pSlotTake",
  "pLoseWinner", "pLoseMailWc", "pLoseDataCount", "pLoseCellStill", "pLoseDrainData",
  "pLoseDrainCtl"]

private def runPOR9 (port : UInt16) (workDir : String) : IO UInt32 := do
  let r ← Rec.new por9Keys
  let e : Runtime.Executor 256 ← Runtime.Executor.newMetered 256 2
  let carriers ← Runtime.startCarriers e 2
  let done ← Gate.new
  let addr := Runtime.loopback port
  let dataBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "d" ev))
    let st ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "dPost" st)
    pure (.ok ())
  let eofBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev1 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "e1" ev1)
      let ev2 ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "e2" ev2))
    let st ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "ePost" st)
    pure (.ok ())
  let resetBody : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    Runtime.PinnedConn.liftIO (α := Unit) (touchMarker workDir "reset_arm")
    let _ ← (Runtime.PinnedConn.route pc).run (fun pc' => do
      let ev ← eAsync (netCapture (Runtime.PinnedConn.readEvent pc' (64 : UInt64)))
      eIO (recordEv r "r" ev))
    let st ← Runtime.PinnedConn.state pc
    Runtime.PinnedConn.liftIO (α := Unit) (putState r "rPost" st)
    pure (.ok ())
  let actor : Task.EAsync IO.Error Unit := do
    let resD ← connectCapture e addr dataBody
    eIO (r.put "dExit" (connExit resD))
    let resE ← connectCapture e addr eofBody
    eIO (r.put "eExit" (connExit resE))
    let resR ← connectCapture e addr resetBody
    eIO (r.put "rExit" (connExit resR))
    let witness ← eIO (Task.Join.new : IO (Task.Join Unit))
    let sRes ← armCapture (Runtime.Submitted.start (show Task.Async Nat from do
      let push ← Task.Async.push
      aIO (Task.Join.resolveFirst witness push ())
      pure 9))
    let slot ← needSlot sRes
    let _ ← eAsync (joinAwait witness)
    let unbound ← eIO do
      let cancel ← Task.Cancel.new
      let ctx := Task.Ctx.unbound cancel (Runtime.sharedPush e)
      let res ← runWithCtxVal ctx
        (show Task.Async (Except OwnerArmRefusal String) from
          Runtime.selectOwner (Runtime.SelectArm.submitted slot (fun n => s!"v:{n}")) [])
      pure (match res with
        | some (.ok v) => "ok:" ++ v
        | some (.error er) => "err:" ++ refusalText er
        | none => "parked")
    let slotTake ← eIO (Runtime.Submitted.take? slot)
    let (q, reg) ← makeWakeQueue e
    let cell ← eIO (Task.Join.resolved (α := String) "cell-winner")
    let mailOp : Task.Async OwnerReady := Mpsc.awaitOwner q
    let sMail ← needSlot (← armCapture (Runtime.Submitted.start mailOp))
    let _ ← eBase (Mpsc.tryOfferControl q (88 : Nat))
    let _ ← eBase (Mpsc.tryOffer q (77 : Nat))
    let armMail : OwnerReady → ArmResult := fun ready => ArmResult.mail ready
    let armCell : String → ArmResult := fun s => ArmResult.cellv s
    let loseWinner ← armCapture (Runtime.selectOwner
      (Runtime.SelectArm.cell cell armCell)
      [Runtime.SelectArm.submitted sMail armMail])
    let mailWc ← eIO (Runtime.Submitted.waiterCount sMail)
    let dataCount ← eBase (Mpsc.dataCount q)
    let cellStill ← eIO (do
      match ← Task.Join.value? cell with
      | some v => pure s!"some:{v}"
      | none => pure "none")
    let tr ← eIO (MpscControl.turn (γ := Nat) (α := Nat) q 8 8 true)
    let _ ← eBase (Mpsc.settleInFlight q (tr.control.length + tr.data.length))
    let drainData := match tr.data with | [v] => natText v | _ => "other"
    let drainCtl := match tr.control with | [v] => natText v | _ => "other"
    eIO do
      r.put "pUnbound" unbound
      r.put "pSlotTake" (optText natText slotTake)
      r.put "pLoseWinner" (selectText loseWinner)
      r.put "pLoseMailWc" (natText mailWc)
      r.put "pLoseDataCount" (natText dataCount.toNat)
      r.put "pLoseCellStill" cellStill
      r.put "pLoseDrainData" drainData
      r.put "pLoseDrainCtl" drainCtl
    cleanupQueue q reg
    eIO done.signal
  let _ ← Runtime.Spawn.spawnCallerLane e actor
  done.wait
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch _ => pure ()
  say (← r.line "record:proxyOwnerReadiness|case=POR9" por9Keys)
  return 0

private def runScenario (id portText workDir : String) : IO UInt32 := do
  let port := (portText.toNat?.getD 0).toUInt16
  match id with
  | "POR1" => runPOR1 port workDir
  | "POR2" => runPOR2 port workDir
  | "POR3" => runPOR3 port workDir
  | "POR4" => runPOR4 port workDir
  | "POR5" => runPOR5 port workDir
  | "POR6" => runPOR6 port workDir
  | "POR7" => runPOR7 port workDir
  | "POR8" => runPOR8 port workDir
  | "POR9" => runPOR9 port workDir
  | _ =>
      IO.eprintln s!"usage: proxyOwnerReadiness <POR1|...|POR9> <port> <workdir>"
      return 2

end ProxyOwnerReadinessContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | [id, port, workDir] =>
      match id with
      | "POR1" | "POR2" | "POR3" | "POR4" | "POR5" | "POR6" | "POR7" | "POR8" | "POR9" =>
          IO.println "proxy-owner-readiness-contract driver"
          (← IO.getStdout).flush
          try
            ProxyOwnerReadinessContract.runScenario id port workDir
          catch err =>
            IO.println s!"record:proxyOwnerReadiness|case={id}|setupError={ProxyOwnerReadinessContract.errorKind err}:{ProxyOwnerReadinessContract.errorText err}"
            (← IO.getStdout).flush
            return 2
      | _ =>
          IO.eprintln s!"usage: proxyOwnerReadiness <POR1|...|POR9> <port> <workdir>"
          return 2
  | _ =>
      IO.eprintln s!"usage: proxyOwnerReadiness <POR1|...|POR9> <port> <workdir>"
      return 2
