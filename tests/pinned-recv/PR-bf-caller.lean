module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Async
import LeanIn.Async.Op
import LeanIn.Sched.Executor
import LeanIn.Net.Tcp
import LeanIn.Net.Error

open LeanIn

@[extern "pr_bf_peer_start"] opaque peerStart : IO UInt32
@[extern "pr_bf_peer_connect"] opaque peerConnect (port : UInt32) : IO UInt32
@[extern "pr_bf_peer_write"] opaque peerWrite (slot : UInt32) (text : String) : IO UInt32
@[extern "pr_bf_peer_shutdown"] opaque peerShutdown (slot : UInt32) : IO UInt32
@[extern "pr_bf_peer_abort"] opaque peerAbort (slot : UInt32) : IO UInt32
@[extern "pr_bf_peer_close"] opaque peerClose (slot : UInt32) : IO UInt32

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def errorDetail (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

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

private def tidNow : IO Nat := do return (← IO.getTID).toNat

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

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (defaults : List (String × String)) : IO Rec := do
  return { m := ← Std.Mutex.new defaults }

private def Rec.put (r : Rec) (k v : String) : IO Unit :=
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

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

-- An IO action lifted into Pinned without registering an extra stop settlement.
private def pinnedIO {α : Type} (act : IO α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared
    (Runtime.Shared.ofEAsync
      (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)))

private def awaitCell {α : Type} (j : LeanIn.Task.Join α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared
    (Runtime.Shared.ofEAsync
      (⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩ :
        LeanIn.Task.EAsync IO.Error α))

private def awaitJoinCell {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩

private abbrev RecvResult := Except LeanIn.Net.Error (Option (Option ByteArray))

private def ownerCtx (e : Sched.Executor LeanIn.Task.Item 256) : IO LeanIn.Task.Ctx := do
  let cancel ← LeanIn.Task.Cancel.new
  let shared := Runtime.sharedPush e
  let ownerWake : Nat → LeanIn.Task.Item → BaseIO Sched.Executor.PinnedAdmission :=
    fun n it => Sched.Executor.tryPushPinnedRaw e n it
  let cap := Sched.Executor.ownerStop e (Sched.Executor.workerId e 0)
  pure (LeanIn.Task.Ctx.at cancel (fun _ it => shared it) shared ownerWake
    (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 none (some cap)
    (Runtime.ownerIdentities e))

-- Await one public `PinnedConn.recvWith?` on the owner lane through the public monadic Task.Async step
-- boundary: the step is armed here with an owner-lane context and its completion callback, and its one
-- settlement is observed by awaiting the join cell. The count key records every completion callback call.
private def armRecvWithCb (e : Sched.Executor LeanIn.Task.Item 256)
    (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) (rec : Rec) (countKey : String)
    (onSettle : RecvResult → IO Unit) :
    Runtime.Pinned (LeanIn.Task.Join RecvResult) := do
  let cell ← pinnedIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join RecvResult))
  let ctx ← pinnedIO (ownerCtx e)
  let _ ← pinnedIO (do
    (Runtime.PinnedConn.recvWith? pc clock controls).step
      (fun (r : RecvResult) (_ : LeanIn.Task.Ctx) => do
        let _ ← bump rec countKey 1
        onSettle r
        let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) r
        pure ())
      ctx)
  pure cell

private def armRecvWith (e : Sched.Executor LeanIn.Task.Item 256)
    (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) (rec : Rec) (countKey : String) :
    Runtime.Pinned (LeanIn.Task.Join RecvResult) :=
  armRecvWithCb e pc clock controls rec countKey (fun _ => pure ())

private def recordRecvOutcome (rec : Rec) (pfx : String) (r : RecvResult) : IO Unit := do
  match r with
  | .ok (some (some bytes)) =>
      Rec.put rec s!"{pfx}Class" "data"
      Rec.put rec s!"{pfx}Hex" (hexBytes bytes)
      Rec.put rec s!"{pfx}Len" (toString bytes.size)
      Rec.put rec s!"{pfx}ErrKind" "none"
      Rec.put rec s!"{pfx}ErrDetailLen" "0"
  | .ok (some none) =>
      Rec.put rec s!"{pfx}Class" "eof"
      Rec.put rec s!"{pfx}Hex" ""
      Rec.put rec s!"{pfx}Len" "0"
      Rec.put rec s!"{pfx}ErrKind" "none"
      Rec.put rec s!"{pfx}ErrDetailLen" "0"
  | .ok none =>
      Rec.put rec s!"{pfx}Class" "none"
      Rec.put rec s!"{pfx}Hex" ""
      Rec.put rec s!"{pfx}Len" "0"
      Rec.put rec s!"{pfx}ErrKind" "none"
      Rec.put rec s!"{pfx}ErrDetailLen" "0"
  | .error e =>
      Rec.put rec s!"{pfx}Class" "error"
      Rec.put rec s!"{pfx}Hex" ""
      Rec.put rec s!"{pfx}Len" "0"
      Rec.put rec s!"{pfx}ErrKind" (netTag e)
      Rec.put rec s!"{pfx}ErrDetailLen" (toString (netDetail e).toUTF8.size)

-- Start the public group route on an ephemeral loopback port and publish the bound port.
private structure Route where
  portCell : Std.Mutex (Option UInt16)
  arrived  : Event
  task     : _root_.Task (Except IO.Error (Except IO.Error Unit))

private def startRoute (e : Sched.Executor LeanIn.Task.Item 256) (carriers : Nat)
    (count? : Option Nat) (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO Route := do
  let portCell ← Std.Mutex.new (none : Option UInt16)
  let arrived ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a =>
        portCell.atomically do set (some a.port)
        Event.signal arrived
    | .v6 _ =>
        throw (IO.userError "PR-bf: route announced a non-IPv4 address")
  let task ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) count? true announce body
      return outcome) _root_.Task.Priority.dedicated
  Event.wait arrived
  let some port ← portCell.atomically do pure (← get)
    | throw (IO.userError "PR-bf: route published no port")
  pure { portCell := portCell, arrived := arrived, task := task }

private def Route.port (r : Route) : IO UInt16 := do
  let some p ← r.portCell.atomically do pure (← get)
    | throw (IO.userError "PR-bf: missing route port")
  pure p

private def eventAt (evs : List Event) (i : Nat) : IO Event := do
  match listAt? evs i with
  | some ev => pure ev
  | none => throw (IO.userError s!"PR-bf: missing event {i}")

-- ---------------------------------------------------------------------------
-- PR-b: machine-op data, short read, clean EOF and typed transport failure
-- ---------------------------------------------------------------------------

async def prbMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock)
    (controls : LeanIn.Runtime.PinnedRecvControls)
    (rec : Rec) (idx : Nat) : String := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.recvWith? c clock controls))
  (do
    let tid ← tidNow
    rec.put (s!"resumeTid{idx}") (toString tid)
    let _ ← bump rec s!"resumeCount{idx}" 1
    match r with
    | .ok (some (some bytes)) =>
        rec.put (s!"class{idx}") "data"
        rec.put (s!"hex{idx}") (hexBytes bytes)
        rec.put (s!"len{idx}") (toString bytes.size)
    | .ok (some none) =>
        rec.put (s!"class{idx}") "eof"
        rec.put (s!"hex{idx}") ""
        rec.put (s!"len{idx}") "0"
    | .ok none =>
        rec.put (s!"class{idx}") "none"
        rec.put (s!"hex{idx}") ""
        rec.put (s!"len{idx}") "0"
    | .error e =>
        rec.put (s!"class{idx}") "error"
        rec.put (s!"errKind{idx}") (netTag e)
        rec.put (s!"errDetailLen{idx}") (toString (netDetail e).toUTF8.size)
        rec.put (s!"hex{idx}") ""
        rec.put (s!"len{idx}") "0")
  return "done"

private def runPRb : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let n := 3
  let entered ← (List.range n).mapM (fun _ => Event.new)
  let doneEv ← (List.range n).mapM (fun _ => Event.new)
  let rec ← Rec.new [
    ("ownerTid", "none"), ("metric0Tid", "none"),
    ("resumeCount0", "0"), ("resumeCount1", "0"), ("resumeCount2", "0"),
    ("dataSize", "64")]
  let idxCell ← Std.Mutex.new (0 : Nat)
  let push := Runtime.sharedPush e
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let idx ← pinnedIO (idxCell.atomically do
        let i ← get
        set (i + 1)
        pure i)
    let ownerTid ← pinnedIO tidNow
    let _ ← pinnedIO (Rec.put rec "ownerTid" (toString ownerTid))
    let _ ← pinnedIO (do
      match listAt? entered idx with
      | some ev => Event.signal ev
      | none => pure ())
    let controls : Runtime.PinnedRecvControls := { size := 64, deadline := none, stop := none }
    let res ← (Runtime.PinnedConn.route pc).run
      (fun pc' => prbMachine pc' push clock controls rec idx)
    let _ ← pinnedIO (do
      match res with
      | .ok _ => Rec.put rec (s!"outer{idx}") "ok"
      | .error _ => Rec.put rec (s!"outer{idx}") "error")
    let _ ← pinnedIO (do
      match listAt? doneEv idx with
      | some ev => Event.signal ev
      | none => pure ())
    pure ()
  let route ← startRoute e 1 (some n) body
  let port ← route.port
  let hcTid ← do
    match ← e.metrics with
    | some ms => pure (match listAt? (ms.map (fun c => c.tid.toNat)) 0 with | some t => t | none => 0)
    | none => pure 0
  Rec.put rec "metric0Tid" (toString hcTid)
  -- Episode 0: peer sends a short payload; requested size is 64.
  let slot0 ← peerConnect port.toUInt32
  if slot0 == 0xffffffff then
    throw (IO.userError "PR-b: peer connect 0 failed")
  Event.wait (← eventAt entered 0)
  if (← peerWrite slot0 "prb-short") != 1 then
    throw (IO.userError "PR-b: peer write short payload failed")
  Event.wait (← eventAt doneEv 0)
  -- Late data after completion.
  let _ ← peerWrite slot0 "prb-late"
  let _ ← peerClose slot0
  -- Episode 1: peer shuts its write side for clean EOF.
  let slot1 ← peerConnect port.toUInt32
  if slot1 == 0xffffffff then
    throw (IO.userError "PR-b: peer connect 1 failed")
  Event.wait (← eventAt entered 1)
  if (← peerShutdown slot1) != 1 then
    throw (IO.userError "PR-b: peer shutdown failed")
  Event.wait (← eventAt doneEv 1)
  let _ ← peerClose slot1
  -- Episode 2: peer aborts with SO_LINGER reset and no data in flight.
  let slot2 ← peerConnect port.toUInt32
  if slot2 == 0xffffffff then
    throw (IO.userError "PR-b: peer connect 2 failed")
  Event.wait (← eventAt entered 2)
  if (← peerAbort slot2) != 1 then
    throw (IO.userError "PR-b: peer abort failed")
  Event.wait (← eventAt doneEv 2)
  -- Finish the route (stop the executor so the route returns after its bodies).
  Sched.Executor.stop e
  let _ ← IO.wait route.task
  let line ← Rec.rowLine rec "record:pinnedRecv|case=PR-b" [
    "ownerTid", "metric0Tid",
    "class0", "hex0", "len0", "resumeCount0", "resumeTid0",
    "class1", "resumeCount1", "resumeTid1",
    "class2", "errKind2", "errDetailLen2", "resumeCount2", "resumeTid2",
    "dataSize"]
  IO.println (line ++ "|done=1")
  return 0

-- ---------------------------------------------------------------------------
-- PR-c: per-call deadline, swept and scheduled branches, no-deadline timer absence
-- ---------------------------------------------------------------------------

private def installHarness (hc : Runtime.HarnessClock) : IO Unit := do
  let clock := Runtime.HarnessClock.clock hc
  let cancel ← LeanIn.Task.Cancel.new
  let retire ← clock.scheduleCancel (600000 : Std.Time.Millisecond.Offset) cancel (pure ()) (pure ())
  retire

private def prcField (branch : String) (idx : Nat) : String :=
  if branch == "nd" then "ndData"
  else match idx with
    | 0 => branch ++ "Data"
    | 1 => branch ++ "Eof"
    | _ => branch ++ "Stall"

private def prcControls (branch : String) (idx : Nat) : Runtime.PinnedRecvControls :=
  if branch == "nd" then
    { size := 64, deadline := none, stop := none }
  else if idx == 2 then
    { size := 64, deadline := some (10 : Std.Time.Millisecond.Offset), stop := none }
  else
    { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := none }

private def runPRcBranch (branch : String) (swept : Bool) (rec : Rec) : IO Unit := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let n := if branch == "nd" then 1 else 3
  let armed ← (List.range n).mapM (fun _ => Event.new)
  let doneEv ← (List.range n).mapM (fun _ => Event.new)
  let lateReady ← (List.range n).mapM (fun _ => Event.new)
  let idxCell ← Std.Mutex.new (0 : Nat)
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let idx ← pinnedIO (idxCell.atomically do
        let i ← get
        set (i + 1)
        pure i)
    if idx >= n then
      pure ()
    else do
      if swept then
        let _ ← pinnedIO (installHarness hc)
        pure ()
      let clock : Runtime.Clock :=
        if swept then { (Runtime.HarnessClock.clock hc) with swept := true }
        else Runtime.HarnessClock.clock hc
      let controls := prcControls branch idx
      let pfx := prcField branch idx
      let countKey := pfx ++ "Count"
      if idx == 2 && swept then
        let _ ← pinnedIO (do
          let mcancel ← LeanIn.Task.Cancel.new
          let mclock := Runtime.HarnessClock.clock hc
          mclock.schedule (10 : Std.Time.Millisecond.Offset) mcancel (pure ()))
        pure ()
      else pure ()
      let cell ← armRecvWith e pc clock controls rec countKey
      let pendArmed ← pinnedIO (Runtime.HarnessClock.pending hc)
      let _ ← pinnedIO (Rec.put rec (pfx ++ "PendArmed") (toString pendArmed))
      let _ ← pinnedIO (do
        match listAt? armed idx with
        | some ev => Event.signal ev
        | none => pure ())
      let r ← awaitCell cell
      let pendAfter ← pinnedIO (Runtime.HarnessClock.pending hc)
      let _ ← pinnedIO (do
        recordRecvOutcome rec pfx r
        Rec.put rec (pfx ++ "PendAfter") (toString pendAfter))
      if idx == 2 then
        let markerCell ← pinnedIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
        let _ ← pinnedIO (do
          let mcancel ← LeanIn.Task.Cancel.new
          let mclock := Runtime.HarnessClock.clock hc
          let _ ← mclock.scheduleCancel (5 : Std.Time.Millisecond.Offset) mcancel
            (do
              let _ ← LeanIn.Task.Join.resolveFirst? markerCell (Runtime.sharedPush e) ()
              pure ())
            (pure ())
          pure ())
        let _ ← pinnedIO (do
          match listAt? lateReady idx with
          | some ev => Event.signal ev
          | none => pure ())
        let _ ← awaitCell markerCell
        let afterLate ← pinnedIO (Rec.finding rec countKey)
        let _ ← pinnedIO (Rec.put rec (pfx ++ "AfterLate") afterLate)
        pure ()
      else pure ()
      let _ ← pinnedIO (do
        match listAt? doneEv idx with
        | some ev => Event.signal ev
        | none => pure ())
      pure ()
  let route ← startRoute e 1 (some n) body
  let port ← route.port
  for idx in List.range n do
    let slot ← peerConnect port.toUInt32
    if slot == 0xffffffff then
      throw (IO.userError s!"PR-c {branch}: peer connect {idx} failed")
    Event.wait (← eventAt armed idx)
    if branch == "nd" then
      if (← peerWrite slot "prc-payload") != 1 then
        throw (IO.userError "PR-c: no-deadline data write failed")
    else if idx == 0 then
      if (← peerWrite slot "prc-payload") != 1 then
        throw (IO.userError "PR-c: data write failed")
    else if idx == 1 then
      if (← peerShutdown slot) != 1 then
        throw (IO.userError "PR-c: EOF shutdown failed")
    else
      let moved ← Runtime.HarnessClock.advance hc
      if !moved then
        throw (IO.userError s!"PR-c {branch}: no deadline to advance to")
      Event.wait (← eventAt lateReady idx)
      let _ ← peerWrite slot "prc-late"
      let moved2 ← Runtime.HarnessClock.advance hc
      if !moved2 then
        throw (IO.userError s!"PR-c {branch}: no late marker to advance to")
    Event.wait (← eventAt doneEv idx)
    let _ ← peerClose slot
  Sched.Executor.stop e
  let _ ← IO.wait route.task
  pure ()

private def runPRc : IO UInt32 := do
  let rec ← Rec.new []
  for branch in ["sw", "sc"] do
    for part in ["Data", "Eof", "Stall"] do
      let p := branch ++ part
      Rec.put rec (p ++ "Class") "none"
      Rec.put rec (p ++ "Hex") ""
      Rec.put rec (p ++ "Len") "0"
      Rec.put rec (p ++ "Count") "0"
      Rec.put rec (p ++ "ErrKind") "none"
      Rec.put rec (p ++ "ErrDetailLen") "0"
      Rec.put rec (p ++ "PendArmed") "0"
      Rec.put rec (p ++ "PendAfter") "0"
      Rec.put rec (p ++ "AfterLate") "0"
  for p in ["ndDataClass", "ndDataHex", "ndDataLen", "ndDataCount", "ndDataErrKind",
      "ndDataErrDetailLen", "ndDataPendArmed", "ndDataPendAfter"] do
    Rec.put rec p (if p == "ndDataClass" || p == "ndDataErrKind" then "none" else "0")
  runPRcBranch "sw" true rec
  runPRcBranch "sc" false rec
  runPRcBranch "nd" false rec
  Rec.put rec "done" "1"
  let keys := [
    "swDataClass", "swDataHex", "swDataLen", "swDataCount", "swDataPendArmed", "swDataPendAfter",
    "swEofClass", "swEofCount", "swEofPendArmed", "swEofPendAfter",
    "swStallClass", "swStallCount", "swStallPendArmed", "swStallPendAfter", "swStallAfterLate",
    "scDataClass", "scDataHex", "scDataLen", "scDataCount", "scDataPendArmed", "scDataPendAfter",
    "scEofClass", "scEofCount", "scEofPendArmed", "scEofPendAfter",
    "scStallClass", "scStallCount", "scStallPendArmed", "scStallPendAfter", "scStallAfterLate",
    "ndDataClass", "ndDataHex", "ndDataLen", "ndDataCount", "ndDataPendArmed", "ndDataPendAfter",
    "done"]
  let line ← Rec.rowLine rec "record:pinnedRecv|case=PR-c" keys
  IO.println line
  return 0

-- ---------------------------------------------------------------------------
-- PR-d: caller stop arm `Task.Task Unit` on ready, parked and read-win paths
-- ---------------------------------------------------------------------------

private def makeStop : IO (LeanIn.Task.Join Unit × LeanIn.Task.Cancel) := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  pure (cell, token)

private def stopAt (stops : List (LeanIn.Task.Join Unit × LeanIn.Task.Cancel)) (idx : Nat) :
    IO (LeanIn.Task.Join Unit × LeanIn.Task.Cancel) := do
  match listAt? stops idx with
  | some s => pure s
  | none => throw (IO.userError s!"PR-d: missing stop handle {idx}")

private def armLateMarker (hc : Runtime.HarnessClock) (e : Sched.Executor LeanIn.Task.Item 256)
    (ms : Nat) : Runtime.Pinned (LeanIn.Task.Join Unit) := do
  let markerCell ← pinnedIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let _ ← pinnedIO (do
    let mcancel ← LeanIn.Task.Cancel.new
    let mclock := Runtime.HarnessClock.clock hc
    let _ ← mclock.scheduleCancel (Std.Time.Millisecond.Offset.ofNat ms) mcancel
      (do
        let _ ← LeanIn.Task.Join.resolveFirst? markerCell (Runtime.sharedPush e) ()
        pure ())
      (pure ())
    pure ())
  pure markerCell

private def runPRd : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let n := 4
  let stops ← (List.range n).mapM (fun _ => makeStop)
  let armed ← (List.range n).mapM (fun _ => Event.new)
  let lateReady ← (List.range n).mapM (fun _ => Event.new)
  let doneEv ← (List.range n).mapM (fun _ => Event.new)
  let idxCell ← Std.Mutex.new (0 : Nat)
  let rec ← Rec.new []
  for p in ["tok", "cell", "ready", "rw"] do
    for k in ["Class", "Count", "PendArmed", "WaiterArmed", "PendAfter", "WaiterAfter",
        "AfterLate", "Hex", "Len", "ErrKind", "ErrDetailLen"] do
      Rec.put rec (p ++ k) (if k == "Class" || k == "ErrKind" then "none" else if k == "Hex" then "" else "0")
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    let idx ← pinnedIO (idxCell.atomically do
        let i ← get
        set (i + 1)
        pure i)
    if idx >= n then
      pure ()
    else do
      let pfx := match idx with
        | 0 => "tok"
        | 1 => "cell"
        | 2 => "ready"
        | _ => "rw"
      let countKey := pfx ++ "Count"
      let (scell, stoken) ← pinnedIO (stopAt stops idx)
      let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
      let controls : Runtime.PinnedRecvControls :=
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let cell ← armRecvWith e pc clock controls rec countKey
      let pendArmed ← pinnedIO (Runtime.HarnessClock.pending hc)
      let waiterArmed ← pinnedIO (LeanIn.Task.Join.waiterCount scell)
      let _ ← pinnedIO (do
        Rec.put rec (pfx ++ "PendArmed") (toString pendArmed)
        Rec.put rec (pfx ++ "WaiterArmed") (toString waiterArmed))
      let _ ← pinnedIO (do
        match listAt? armed idx with
        | some ev => Event.signal ev
        | none => pure ())
      let r ← awaitCell cell
      let pendAfter ← pinnedIO (Runtime.HarnessClock.pending hc)
      let waiterAfter ← pinnedIO (LeanIn.Task.Join.waiterCount scell)
      let _ ← pinnedIO (do
        recordRecvOutcome rec pfx r
        Rec.put rec (pfx ++ "PendAfter") (toString pendAfter)
        Rec.put rec (pfx ++ "WaiterAfter") (toString waiterAfter))
      if idx == 2 then
        let _ ← pinnedIO (do
          match listAt? doneEv idx with
          | some ev => Event.signal ev
          | none => pure ())
        pure ()
      else
        let markerCell ← armLateMarker hc e 5
        let _ ← pinnedIO (do
          match listAt? lateReady idx with
          | some ev => Event.signal ev
          | none => pure ())
        let _ ← awaitCell markerCell
        let afterLate ← pinnedIO (Rec.finding rec countKey)
        let _ ← pinnedIO (Rec.put rec (pfx ++ "AfterLate") afterLate)
        let _ ← pinnedIO (do
          match listAt? doneEv idx with
          | some ev => Event.signal ev
          | none => pure ())
        pure ()
  let route ← startRoute e 1 (some n) body
  let port ← route.port
  let push := Runtime.sharedPush e
  -- Episode 0: parked token firing from the caller thread; markers read immediately after cancel returns.
  let slot0 ← peerConnect port.toUInt32
  if slot0 == 0xffffffff then throw (IO.userError "PR-d: connect 0 failed")
  Event.wait (← eventAt armed 0)
  let (c0, t0) ← stopAt stops 0
  let stop0 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk c0 t0
  let waiterBefore ← LeanIn.Task.Join.waiterCount c0
  let pendBefore ← Runtime.HarnessClock.pending hc
  Rec.put rec "tokWaiterBefore" (toString waiterBefore)
  Rec.put rec "tokPendBefore" (toString pendBefore)
  LeanIn.Task.Task.cancel stop0 push ()
  let waiterAfterCancel ← LeanIn.Task.Join.waiterCount c0
  let pendAfterCancel ← Runtime.HarnessClock.pending hc
  Rec.put rec "tokWaiterAfterCancel" (toString waiterAfterCancel)
  Rec.put rec "tokPendAfterCancel" (toString pendAfterCancel)
  Event.wait (← eventAt lateReady 0)
  let _ ← peerWrite slot0 "prd-late"
  let moved0 ← Runtime.HarnessClock.advance hc
  if !moved0 then throw (IO.userError "PR-d: no marker to advance on token episode")
  Event.wait (← eventAt doneEv 0)
  let _ ← peerClose slot0
  -- Episode 1: parked direct stop-cell resolution without setting the token.
  let slot1 ← peerConnect port.toUInt32
  if slot1 == 0xffffffff then throw (IO.userError "PR-d: connect 1 failed")
  Event.wait (← eventAt armed 1)
  let (c1, t1) ← stopAt stops 1
  Rec.put rec "cellWaiterBefore" (toString (← LeanIn.Task.Join.waiterCount c1))
  LeanIn.Task.Join.resolveFirst c1 push ()
  let tokenSet1 ← LeanIn.Task.Cancel.isSet t1
  Rec.put rec "cellTokenUnset" (if tokenSet1 then "0" else "1")
  Event.wait (← eventAt lateReady 1)
  let _ ← peerWrite slot1 "prd-late"
  let moved1 ← Runtime.HarnessClock.advance hc
  if !moved1 then throw (IO.userError "PR-d: no marker to advance on cell episode")
  Event.wait (← eventAt doneEv 1)
  Rec.put rec "cellWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount c1))
  Rec.put rec "cellPendAfter" (toString (← Runtime.HarnessClock.pending hc))
  let _ ← peerClose slot1
  -- Episode 2: ready firing: stop fired before recvWith? is invoked.
  let (c2, t2) ← stopAt stops 2
  let stop2 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk c2 t2
  LeanIn.Task.Task.cancel stop2 push ()
  let slot2 ← peerConnect port.toUInt32
  if slot2 == 0xffffffff then throw (IO.userError "PR-d: connect 2 failed")
  Event.wait (← eventAt armed 2)
  Event.wait (← eventAt doneEv 2)
  Rec.put rec "readyTokenSet" (if ← LeanIn.Task.Cancel.isSet t2 then "1" else "0")
  Rec.put rec "readyWaiterDone" (toString (← LeanIn.Task.Join.waiterCount c2))
  Rec.put rec "readyPendDone" (toString (← Runtime.HarnessClock.pending hc))
  let _ ← peerClose slot2
  -- Episode 3: read win, then stop fired through both token and cell after the result.
  let slot3 ← peerConnect port.toUInt32
  if slot3 == 0xffffffff then throw (IO.userError "PR-d: connect 3 failed")
  Event.wait (← eventAt armed 3)
  let (c3, t3) ← stopAt stops 3
  let _ ← peerWrite slot3 "prd-win"
  Event.wait (← eventAt lateReady 3)
  Rec.put rec "rwWaiterAfterResult" (toString (← LeanIn.Task.Join.waiterCount c3))
  let stop3 : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk c3 t3
  LeanIn.Task.Task.cancel stop3 push ()
  LeanIn.Task.Join.resolveFirst c3 push ()
  Rec.put rec "rwWaiterAfterStop" (toString (← LeanIn.Task.Join.waiterCount c3))
  let moved3 ← Runtime.HarnessClock.advance hc
  if !moved3 then throw (IO.userError "PR-d: no marker to advance on read-win episode")
  Event.wait (← eventAt doneEv 3)
  Rec.put rec "rwPendDone" (toString (← Runtime.HarnessClock.pending hc))
  let _ ← peerClose slot3
  Sched.Executor.stop e
  let _ ← IO.wait route.task
  Rec.put rec "done" "1"
  let keys := [
    "tokClass", "tokCount", "tokErrKind", "tokErrDetailLen", "tokPendArmed", "tokWaiterArmed",
    "tokWaiterBefore", "tokPendBefore", "tokWaiterAfterCancel", "tokPendAfterCancel",
    "tokPendAfter", "tokWaiterAfter", "tokAfterLate",
    "cellClass", "cellCount", "cellErrKind", "cellErrDetailLen", "cellPendArmed", "cellWaiterArmed",
    "cellWaiterBefore", "cellTokenUnset", "cellPendAfter", "cellWaiterAfter", "cellAfterLate",
    "readyClass", "readyCount", "readyErrKind", "readyErrDetailLen", "readyPendArmed", "readyWaiterArmed",
    "readyTokenSet", "readyWaiterDone", "readyPendDone",
    "rwClass", "rwHex", "rwLen", "rwCount", "rwPendArmed", "rwWaiterArmed",
    "rwPendAfter", "rwWaiterAfterResult", "rwWaiterAfterStop", "rwPendDone", "rwAfterLate",
    "done"]
  let line ← Rec.rowLine rec "record:pinnedRecv|case=PR-d" keys
  IO.println line
  return 0

-- ---------------------------------------------------------------------------
-- PR-e: owner executor close: `.closed`, cleanup once, compiled route abort
-- ---------------------------------------------------------------------------

private def ioKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def stepDirectOnce (e : Sched.Executor LeanIn.Task.Item 256)
    (pc : Runtime.PinnedConn) (clock : Runtime.Clock)
    (controls : Runtime.PinnedRecvControls) (rec : Rec) (pfx : String) : IO Unit := do
  let cell ← LeanIn.Task.Join.new
  let ctx ← ownerCtx e
  (Runtime.PinnedConn.recvWith? pc clock controls).step
    (fun (r : RecvResult) (_ : LeanIn.Task.Ctx) => do
      let _ ← bump rec (pfx ++ "Count") 1
      recordRecvOutcome rec pfx r
      let _ ← LeanIn.Task.Join.resolveFirst? cell (Runtime.sharedPush e) r
      pure ())
    ctx

async def preAbortMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : Runtime.Clock) (controls : Runtime.PinnedRecvControls)
    (rec : Rec) : String := do
  let r : Except LeanIn.Net.Error (Option (Option ByteArray)) :=
    await (LeanIn.Async.awaitOp push (LeanIn.Runtime.PinnedConn.recvWith? c clock controls))
  (do
    let _ ← bump rec "abortResumeCount" 1
    recordRecvOutcome rec "abort" r)
  return "done"

private def runPRe : IO UInt32 := do
  let rec ← Rec.new []
  for p in ["ready", "parked", "rr"] do
    for k in ["Class", "Count", "ErrKind", "ErrDetailLen", "Waiter", "Pending",
        "PendArmed", "WaiterArmed", "PendAfter", "WaiterAfter", "CountAfterLate",
        "WaiterAfterLate"] do
      Rec.put rec (p ++ k) (if k == "Class" || k == "ErrKind" then "none" else "0")
  for k in ["rrOuterKind", "rrOuterDetailLen"] do Rec.put rec k (if k == "rrOuterKind" then "none" else "0")
  for k in ["abortCount", "abortKind", "abortDetailLen", "abortResumeCount",
      "abortOuterKind"] do
    Rec.put rec k (if k == "abortKind" || k == "abortOuterKind" then "none" else "0")
  let pushOf (e : Sched.Executor LeanIn.Task.Item 256) := Runtime.sharedPush e
  -- (1) Direct/monadic ready path: owner close taken before recvWith? registration.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let entered ← Event.new
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _ ← pinnedIO (do
        pcCell.atomically do set (some pc)
        Event.signal entered)
      pure ()
    let route ← startRoute e 1 (some 1) body
    let port ← route.port
    let slot ← peerConnect port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "PR-e ready: peer connect failed")
    Event.wait entered
    let _ ← IO.wait route.task
    Sched.Executor.stop e
    let some pc ← pcCell.atomically do pure (← get)
      | throw (IO.userError "PR-e ready: no PinnedConn recorded")
    let (scell, stoken) ← makeStop
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    let controls : Runtime.PinnedRecvControls :=
      { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
    stepDirectOnce e pc clock controls rec "ready"
    let _ ← peerWrite slot "pre-late"
    let _ ← peerClose slot
    Rec.put rec "readyWaiter" (toString (← LeanIn.Task.Join.waiterCount scell))
    Rec.put rec "readyPending" (toString (← Runtime.HarnessClock.pending hc))
  -- (2) Direct/monadic parked path: owner close while parked with deadline and stop armed.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let armed ← Event.new
    let doneEv ← Event.new
    let (scell, stoken) ← makeStop
    let idxCell ← Std.Mutex.new (0 : Nat)
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
      let controls : Runtime.PinnedRecvControls :=
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let _cell ← armRecvWithCb e pc clock controls rec "parkedCount" (fun r => do
        let pendAfter ← Runtime.HarnessClock.pending hc
        let waiterAfter ← LeanIn.Task.Join.waiterCount scell
        recordRecvOutcome rec "parked" r
        Rec.put rec "parkedPendAfter" (toString pendAfter)
        Rec.put rec "parkedWaiterAfter" (toString waiterAfter)
        Event.signal doneEv)
      let pendArmed ← pinnedIO (Runtime.HarnessClock.pending hc)
      let waiterArmed ← pinnedIO (LeanIn.Task.Join.waiterCount scell)
      let _ ← pinnedIO (do
        Rec.put rec "parkedPendArmed" (toString pendArmed)
        Rec.put rec "parkedWaiterArmed" (toString waiterArmed))
      let _ ← Runtime.Pinned.handle
        (do
          let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _ => Event.signal armed)
          pure ())
        (fun _ => pure ())
      pure ()
    let route ← startRoute e 1 (some 1) body
    let port ← route.port
    let slot ← peerConnect port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "PR-e parked: peer connect failed")
    Event.wait armed
    Sched.Executor.stop e
    Event.wait doneEv
    let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
    LeanIn.Task.Task.cancel stop (pushOf e) ()
    let _ ← peerWrite slot "pre-late"
    let moved ← Runtime.HarnessClock.advance hc
    Rec.put rec "parkedAdvanceMoved" (if moved then "1" else "0")
    let countAfterLate ← Rec.finding rec "parkedCount"
    let waiterAfterLate ← LeanIn.Task.Join.waiterCount scell
    Rec.put rec "parkedCountAfterLate" countAfterLate
    Rec.put rec "parkedWaiterAfterLate" (toString waiterAfterLate)
    let _ ← peerClose slot
    let _ ← IO.wait route.task
  -- (3) Owner-lane route-run step: recvWith? stepped directly inside route.run; operation's own .closed.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let armed ← Event.new
    let doneEv ← Event.new
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let (scell, stoken) ← makeStop
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
      let controls : Runtime.PinnedRecvControls :=
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := some stop }
      let routeVal ← (Runtime.PinnedConn.route pc).run
        (fun pc' => ⟨fun k ctx => do
          (Runtime.PinnedConn.recvWith? pc' clock controls).step
            (fun (r : RecvResult) (_ : LeanIn.Task.Ctx) => do
              let _ ← bump rec "rrCount" 1
              recordRecvOutcome rec "rr" r
              k (.ok r) ctx)
            ctx
          Event.signal armed
          pure ()⟩)
      let _ ← pinnedIO (do
        match routeVal with
        | .ok _ => Rec.put rec "rrOuterKind" "none"
        | .error e =>
            Rec.put rec "rrOuterKind" (ioKind e)
            Rec.put rec "rrOuterDetailLen" (toString (errorDetail e).toUTF8.size)
        Event.signal doneEv)
      pure ()
    let route ← startRoute e 1 (some 1) body
    let port ← route.port
    let slot ← peerConnect port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "PR-e route-run: peer connect failed")
    Event.wait armed
    Sched.Executor.stop e
    let _ ← peerWrite slot "pre-late"
    let _ ← peerClose slot
    let _ ← IO.wait route.task
    Event.wait doneEv
  -- (4) Compiled pinned-body route control: PinnedConnRoute.awaitOp closed abort.
  do
    let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let entered ← Event.new
    let doneEv ← Event.new
    let pcCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let controls : Runtime.PinnedRecvControls :=
        { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := none }
      let _ ← pinnedIO (Event.signal entered)
      let routeVal ← (Runtime.PinnedConn.route pc).run
        (fun pc' => ⟨fun k ctx =>
          preAbortMachine.runWithAbort pc' ctx.«local» (pushOf e) clock controls rec
            ({ done := fun v => k (.ok v) ctx,
               fail := fun err => k (.error err) ctx } : LeanIn.Async.CompletionOf IO.Error String)
            (fun reason => do
              let _ ← bump rec "abortCount" 1
              Rec.put rec "abortKind" (ioKind reason)
              Rec.put rec "abortDetailLen" (toString (errorDetail reason).toUTF8.size)
              pure ())⟩)
      let _ ← pinnedIO (do
        match routeVal with
        | .ok _ => Rec.put rec "abortOuterKind" "none"
        | .error _ => Rec.put rec "abortOuterKind" "closedError"
        Event.signal doneEv)
      pure ()
    let route ← startRoute e 1 (some 1) body
    let port ← route.port
    let slot ← peerConnect port.toUInt32
    if slot == 0xffffffff then throw (IO.userError "PR-e compiled: peer connect failed")
    Event.wait entered
    -- Wait on the explicit observable that the receive armed its per-call timer on the loop wheel.
    let mut armedOk := false
    let mut tries := 0
    while !armedOk && tries < 2000000 do
      let p ← Runtime.HarnessClock.pending hc
      if p >= 1 then armedOk := true
      tries := tries + 1
    if !armedOk then throw (IO.userError "PR-e compiled: receive did not arm its deadline timer")
    Sched.Executor.stop e
    let _ ← peerWrite slot "pre-late"
    let _ ← peerClose slot
    let _ ← IO.wait route.task
    Event.wait doneEv
  Rec.put rec "done" "1"
  let keys := [
    "readyClass", "readyErrKind", "readyErrDetailLen", "readyCount", "readyWaiter", "readyPending",
    "parkedClass", "parkedErrKind", "parkedErrDetailLen", "parkedCount",
    "parkedPendArmed", "parkedWaiterArmed", "parkedPendAfter", "parkedWaiterAfter",
    "parkedAdvanceMoved", "parkedCountAfterLate", "parkedWaiterAfterLate",
    "rrClass", "rrErrKind", "rrErrDetailLen", "rrCount", "rrOuterKind", "rrOuterDetailLen",
    "abortCount", "abortKind", "abortDetailLen", "abortResumeCount", "abortOuterKind",
    "done"]
  let line ← Rec.rowLine rec "record:pinnedRecv|case=PR-e" keys
  IO.println line
  return 0

-- ---------------------------------------------------------------------------
-- PR-f: typed expiry preservation, new receive constructors, retained APIs
-- ---------------------------------------------------------------------------

private def recordOpt (rec : Rec) (pfx : String) (r : Option (Option ByteArray)) : IO Unit := do
  match r with
  | none =>
      Rec.put rec (pfx ++ "Class") "none"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | some none =>
      Rec.put rec (pfx ++ "Class") "eof"
      Rec.put rec (pfx ++ "Hex") ""
      Rec.put rec (pfx ++ "Len") "0"
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"
  | some (some bytes) =>
      Rec.put rec (pfx ++ "Class") "data"
      Rec.put rec (pfx ++ "Hex") (hexBytes bytes)
      Rec.put rec (pfx ++ "Len") (toString bytes.size)
      Rec.put rec (pfx ++ "ErrKind") "none"
      Rec.put rec (pfx ++ "ErrDetailLen") "0"

-- Step one typed Net.Error operation and advance the harness clock once the operation parked.
private def timedStep {α : Type} (hc : Runtime.HarnessClock)
    (op : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.Async (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => do
    let cell ← LeanIn.Task.Join.new (α := Except LeanIn.Net.Error α)
    let armed ← Event.new
    let _task ← IO.asTask (do
        Event.wait armed
        let mut ok := false
        let mut tries := 0
        while !ok && tries < 2000000 do
          if (← Runtime.HarnessClock.pending hc) >= 1 then
            ok := true
          tries := tries + 1
        if !ok then
          throw (IO.userError "PR-f: typed receive did not arm its deadline timer")
        let _ ← Runtime.HarnessClock.advance hc
        pure ()) _root_.Task.Priority.dedicated
    op.step (fun (r : Except LeanIn.Net.Error α) ctx' => do
        let _ ← LeanIn.Task.Join.resolveFirst? cell ctx'.resume r
        pure ()) ctx
    Event.signal armed
    match ← cell.value? with
    | some v => k v ctx
    | none => LeanIn.Task.Join.onReady cell ctx (fun v ctx' => k v ctx')⟩

private def waitPendingThenAdvance (hc : Runtime.HarnessClock) (ev : Event) : IO Unit := do
  Event.wait ev
  let mut ok := false
  let mut tries := 0
  while !ok && tries < 2000000 do
    if (← Runtime.HarnessClock.pending hc) >= 1 then
      ok := true
    tries := tries + 1
  if !ok then
    throw (IO.userError "PR-f: no harness timer became pending")
  let _ ← Runtime.HarnessClock.advance hc
  pure ()

private def pinnedEpisode (e : Sched.Executor LeanIn.Task.Item 256)
    (addr : Std.Net.SocketAddress) (hc : Runtime.HarnessClock)
    (slotRef : IO.Ref Nat) (rec : Rec) (pfx : String)
    (controls : Runtime.PinnedRecvControls)
    (action : UInt32 → IO Unit) : LeanIn.Task.Async Unit := do
  let slot ← LeanIn.Task.Async.ofIO (slotRef.modifyGet fun n => (n, n + 1))
  let armed ← monadLift Event.new
  let _task ← monadLift (IO.asTask (do
      Event.wait armed
      action slot.toUInt32) _root_.Task.Priority.dedicated)
  let clock := Runtime.HarnessClock.clock hc
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let cell ← armRecvWith e pc clock controls rec (pfx ++ "Count")
    let _ ← pinnedIO (Event.signal armed)
    let r ← awaitCell cell
    let _ ← pinnedIO (recordRecvOutcome rec pfx r)
    pure (.ok ())
  let res ← Runtime.connectPinned e addr (5000 : UInt32) body
  match res with
  | .ok (.done _) => pure ()
  | .ok (.lost _) => pure ()
  | .error _ => pure ()

private def retainedEpisode (e : Sched.Executor LeanIn.Task.Item 256)
    (addr : Std.Net.SocketAddress) (hc : Runtime.HarnessClock)
    (slotRef : IO.Ref Nat) (rec : Rec) : LeanIn.Task.Async Unit := do
  let slot ← LeanIn.Task.Async.ofIO (slotRef.modifyGet fun n => (n, n + 1))
  let startEv ← monadLift Event.new
  let _writeTask ← monadLift (IO.asTask (do
      Event.wait startEv
      let _ ← peerWrite slot.toUInt32 "prf-data"
      pure ()) _root_.Task.Priority.dedicated)
  let timeoutEv ← monadLift Event.new
  let _timeoutTask ← monadLift (IO.asTask (waitPendingThenAdvance hc timeoutEv) _root_.Task.Priority.dedicated)
  let afterEv ← monadLift Event.new
  let _afterTask ← monadLift (IO.asTask (waitPendingThenAdvance hc afterEv) _root_.Task.Priority.dedicated)
  let clock := Runtime.HarnessClock.clock hc
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let _ ← pinnedIO (Event.signal startEv)
    let d ← Runtime.PinnedConn.recv? pc 64
    let _ ← pinnedIO (recordOpt rec "retainedData" d)
    let _ ← pinnedIO (Event.signal timeoutEv)
    let t ← Runtime.PinnedConn.recvTimeout pc clock (10 : Std.Time.Millisecond.Offset) 64
    let _ ← pinnedIO (recordOpt rec "retainedTimeout" t)
    let _ ← pinnedIO (Event.signal afterEv)
    let a ← Runtime.PinnedConn.recvTimeoutAfterSubmit pc clock.schedule
      (10 : Std.Time.Millisecond.Offset) 64
    let _ ← pinnedIO (recordOpt rec "retainedAfter" a)
    pure (.ok ())
  let res ← Runtime.connectPinned e addr (5000 : UInt32) body
  match res with
  | .ok (.done _) => pure ()
  | .ok (.lost _) => pure ()
  | .error _ => pure ()

private def closedEpisode (e : Sched.Executor LeanIn.Task.Item 256)
    (addr : Std.Net.SocketAddress) (hc : Runtime.HarnessClock)
    (slotRef : IO.Ref Nat) (rec : Rec) : LeanIn.Task.Async Unit := do
  let _slot ← LeanIn.Task.Async.ofIO (slotRef.modifyGet fun n => (n, n + 1))
  let armed ← monadLift Event.new
  let _task ← monadLift (IO.asTask (do
      Event.wait armed
      Sched.Executor.stop e) _root_.Task.Priority.dedicated)
  let clock := Runtime.HarnessClock.clock hc
  let body : Runtime.PinnedConn → Runtime.Pinned (Except IO.Error Unit) := fun pc => do
    let controls : Runtime.PinnedRecvControls :=
      { size := 64, deadline := some (1000 : Std.Time.Millisecond.Offset), stop := none }
    let _cell ← armRecvWithCb e pc clock controls rec "newClosedCount" (fun r => do
      recordRecvOutcome rec "newClosed" r)
    let _ ← Runtime.Pinned.handle
      (do
        let _ ← Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _ => Event.signal armed)
        pure ())
      (fun _ => pure ())
    pure (.ok ())
  let res ← Runtime.connectPinned e addr (5000 : UInt32) body
  match res with
  | .ok (.done _) => pure ()
  | .ok (.lost _) => pure ()
  | .error _ => pure ()

private def runPRf : IO UInt32 := do
  let rec ← Rec.new []
  for p in ["typed", "newDeadline", "newData", "newEof", "newErr", "newCancelled", "newClosed",
      "retainedData", "retainedTimeout", "retainedAfter"] do
    for k in ["Class", "Count", "Hex", "Len", "ErrKind", "ErrDetailLen"] do
      Rec.put rec (p ++ k) (if k == "Class" || k == "ErrKind" then "none" else if k == "Hex" then "" else "0")
  let port ← peerStart
  if port == 0 then
    throw (IO.userError "PR-f: peer listener did not bind")
  let addr := Runtime.loopback port.toUInt16
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let slotRef ← IO.mkRef (0 : Nat)
  let clock := Runtime.HarnessClock.clock hc
  let program : LeanIn.Task.Async (Except LeanIn.Net.Error Unit) := do
    -- Typed existing PinnedClient deadline path on a silent loopback peer under the harness clock.
    let _slotTyped ← LeanIn.Task.Async.ofIO (slotRef.modifyGet fun n => (n, n + 1))
    let pcRes ← LeanIn.Net.Tcp.PinnedClient.connect addr (5000 : Std.Time.Millisecond.Offset)
    match pcRes with
    | .ok pc =>
        let hooks ← monadLift Runtime.Hooks.new
        let (scell, stoken) ← monadLift makeStop
        let stop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk scell stoken
        let r ← timedStep hc (LeanIn.Net.Tcp.PinnedClient.recv? pc hooks clock stop
          (some (10 : Std.Time.Millisecond.Offset)))
        monadLift (recordRecvOutcome rec "typed" r)
    | .error err =>
        monadLift (Rec.put rec "typedClass" "connectError")
    -- New receive per-call deadline on the same silent peer/clock.
    let newDeadlineControls : Runtime.PinnedRecvControls :=
      { size := 64, deadline := some (10 : Std.Time.Millisecond.Offset), stop := none }
    let _ ← pinnedEpisode e addr hc slotRef rec "newDeadline" newDeadlineControls
      (fun _ => do
        let _ ← Runtime.HarnessClock.advance hc
        pure ())
    -- Option shapes and typed constructors on the new receive.
    let dataControls : Runtime.PinnedRecvControls :=
      { size := 64, deadline := none, stop := none }
    let _ ← pinnedEpisode e addr hc slotRef rec "newData" dataControls
      (fun slot => do
        let _ ← peerWrite slot "prf-data"
        pure ())
    let _ ← pinnedEpisode e addr hc slotRef rec "newEof" dataControls
      (fun slot => do
        let _ ← peerShutdown slot
        pure ())
    let _ ← pinnedEpisode e addr hc slotRef rec "newErr" dataControls
      (fun slot => do
        let _ ← peerAbort slot
        pure ())
    let (cancellCell, cancellToken) ← monadLift makeStop
    let cancelStop : LeanIn.Task.Task Unit := LeanIn.Task.Task.mk cancellCell cancellToken
    let cancelControls : Runtime.PinnedRecvControls :=
      { size := 64, deadline := none, stop := some cancelStop }
    let _ ← pinnedEpisode e addr hc slotRef rec "newCancelled" cancelControls
      (fun _ => do
        LeanIn.Task.Task.cancel cancelStop (Runtime.sharedPush e) ()
        pure ())
    -- Retained PinnedConn operations.
    let _ ← retainedEpisode e addr hc slotRef rec
    -- Owner close on the new receive, last because it stops this executor.
    let _ ← closedEpisode e addr hc slotRef rec
    pure (.ok ())
  let _ ← Runtime.withCarrierLoop fun lp => do
    let out ← Runtime.runOn lp e program
    pure out
  Rec.put rec "done" "1"
  let keys := [
    "typedClass", "typedErrKind", "typedErrDetailLen",
    "newDeadlineClass", "newDeadlineErrKind", "newDeadlineCount",
    "newDataClass", "newDataHex", "newDataLen", "newDataCount",
    "newEofClass", "newEofCount",
    "newErrClass", "newErrErrKind", "newErrErrDetailLen", "newErrCount",
    "newCancelledClass", "newCancelledErrKind", "newCancelledCount",
    "newClosedClass", "newClosedErrKind", "newClosedCount",
    "retainedDataClass", "retainedDataHex", "retainedDataLen",
    "retainedTimeoutClass", "retainedTimeoutErrKind",
    "retainedAfterClass", "retainedAfterErrKind",
    "done"]
  let line ← Rec.rowLine rec "record:pinnedRecv|case=PR-f" keys
  IO.println line
  return 0

private def usage : IO UInt32 := do
  IO.eprintln "usage: PR-b|PR-c|PR-d|PR-e|PR-f"
  return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["PR-b"] =>
      try runPRb
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | ["PR-c"] =>
      try runPRc
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | ["PR-d"] =>
      try runPRd
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | ["PR-e"] =>
      try runPRe
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | ["PR-f"] =>
      try runPRf
      catch e =>
        IO.eprintln s!"setup: {e}"
        return 2
  | _ => usage
