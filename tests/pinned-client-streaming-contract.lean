import LeanIn.Net.Tcp
import LeanIn.Runtime.Net
import LeanIn.Async

open LeanIn

/-!
# Pinned client streaming contract caller

A downstream Lean caller: it imports `LeanIn.Net.Tcp` and `LeanIn.Runtime.Net` and drives only public
operations (`Runtime.serveGroupCarriers`, `Runtime.Pinned.liftIO`, `Runtime.Pinned.awaitTask`,
`Runtime.Pinned.spawn`/`await`, `Runtime.Pinned.startOn`, `Runtime.PinnedEntry.await`,
`PinnedClient.connect`, `PinnedClient.openSession`, `ClientSession.openStream`, `StreamHandle.*`,
`PinnedBodySource`, and public executor/task entries). Peers are local loopback Python processes the shell
fixture starts. The caller prints one structured record line per scenario; the shell fixture owns every
assertion.
-/

namespace PinnedClientStreamingContract

private abbrev Exec := LeanIn.Sched.Executor LeanIn.Task.Item 256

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

private def netWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def netMsg : LeanIn.Net.Error → String
  | .connect m => m
  | .dns m     => m
  | .io m      => m
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"

private def netText : LeanIn.Net.Error → String := netMsg

private def unitWord : Except LeanIn.Net.Error Unit → String
  | .ok ()    => "ok"
  | .error e  => "error:" ++ netWord e

private def optWord : Except LeanIn.Net.Error (Option ByteArray) → String
  | .ok none     => "ok:none"
  | .ok (some b) => "ok:some:" ++ hexBytes b
  | .error e     => "error:" ++ netWord e

private def bodyWord : Except LeanIn.Net.Error LeanIn.Net.Tcp.PinnedBodySource → String
  | .ok _    => "ok"
  | .error e => "error:" ++ netWord e

private def streamWord : Except LeanIn.Net.Error LeanIn.Net.Tcp.StreamHandle → String
  | .ok _    => "ok"
  | .error e => "error:" ++ netWord e

private def errMsgOf {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _    => "none"
  | .error e => netMsg e

private def settleText {α : Type} : Runtime.PinnedEntrySettlement α → String
  | .completed _ => "completed"
  | .failed _    => "failed"
  | .cancelled _ => "cancelled"
  | .laneStopped => "laneStopped"

private def refusalText : Runtime.PinnedEntryRefusal → String
  | .noIdentity         => "noIdentity"
  | .wrongExecutor      => "wrongExecutor"
  | .unregisteredThread => "unregisteredThread"
  | .stoppedLane        => "stoppedLane"

private def optNatText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def metricTid (e : Exec) (i : Nat) : IO (Option Nat) := do
  match ← LeanIn.Sched.Executor.metrics e with
  | some ms =>
      pure (match listAt? (ms.map (fun c => c.tid.toNat)) i with
        | some t => some t
        | none   => none)
  | none => pure none

-- --- a one-line structured record store ----------------------------------------------------------

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (keys : List String) : IO Rec := do
  let defaults := keys.map fun k =>
    if k == "done" then (k, "1")
    else if k == "route" then (k, "none")
    else if k == "handlerError" then (k, "none")
    else (k, "none")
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
  let line ← Rec.rowLine rec s!"record:pinnedStream|case={caseId}" keys
  IO.println line
  (← IO.getStdout).flush

private def putP (r : Rec) (k v : String) : Runtime.Pinned Unit :=
  Runtime.Pinned.liftIO (α := Unit) (Rec.put r k v)

-- --- channels and gates -------------------------------------------------------------------------

private def chanSendP {α : Type} (ch : LeanIn.Task.Sync.Channel α) (v : α) :
    Runtime.Pinned Unit := do
  let _ ← Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.send ch v)
  pure ()

private def chanRecvP {α : Type} (ch : LeanIn.Task.Sync.Channel α) :
    Runtime.Pinned (LeanIn.Task.Sync.RecvResult α) :=
  Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.recv ch)

private def recvValueText {α : Type} [ToString α] : LeanIn.Task.Sync.RecvResult α → String
  | .value v => "value:" ++ toString v
  | .empty   => "empty"
  | .closed  => "closed"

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

private partial def drainBody (src : LeanIn.Net.Tcp.PinnedBodySource) (acc : ByteArray) (fuel : Nat) :
    Runtime.Pinned (Except LeanIn.Net.Error ByteArray) := do
  if fuel == 0 then
    pure (.ok acc)
  else
    match ← src.next with
    | .error e         => pure (.error e)
    | .ok none         => pure (.ok acc)
    | .ok (some chunk) => drainBody src (acc ++ chunk) (fuel - 1)

-- --- route driver --------------------------------------------------------------------------------

private def runScenario (caseId : String) (p workers : Nat) (rec : Rec) (keys : List String)
    (groupPortFile : String) (bodyFactory : Exec → Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO UInt32 := do
  let e ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 workers
  let hooks ← Runtime.Hooks.new
  let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc =>
    Runtime.Pinned.handle (bodyFactory e pc)
      (fun err => Runtime.Pinned.liftIO (α := Unit)
        (Rec.put rec "handlerError" (errorKind err ++ ":" ++ errorText err)))
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    match addr with
    | .v4 a => IO.FS.writeFile ⟨groupPortFile⟩ (toString a.port ++ "\n")
    | .v6 _ => throw (IO.userError "PCS: non-IPv4 announce")
  let outcome : Except IO.Error (Except IO.Error Unit) ←
    try
      let (_, res) ← Runtime.serveGroupCarriers e hooks p (Runtime.loopback 0) (some 1) true announce body
      pure (.ok res)
    catch err => pure (.error err)
  match outcome with
  | .error err => Rec.put rec "route" ("io:" ++ errorText err)
  | .ok (.error err) => Rec.put rec "route" ("inner:" ++ errorText err)
  | .ok (.ok ()) => Rec.put rec "route" "ok"
  emitRecord rec caseId keys
  return 0

-- =================================================================================================
-- PCS1 — carrier-group Pinned owner-lane streaming exchange
-- =================================================================================================

private def pcs1Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "liftValue", "liftTid", "liftCaught",
   "awaitBeforeTid", "awaitAfterTid", "awaitValue", "peerProgressBeforePumps", "connect",
   "openSession", "openStream", "requestBody", "pump1", "pump2", "pump3", "pull1", "pull2", "pull3",
   "afterPumpTid", "responseBody", "responseHex", "responseLen", "afterEof", "afterDrainTid",
   "sourceTids", "sourceCloseCount", "closeStream", "closeSession"]

private def pcs1Body (rec : Rec) (e : Exec) (port : UInt16) (readyFifo readGoFifo progressFile : String) :
    Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  putP rec "metric0Tid" (optNatText m0)
  -- Pinned.liftIO: value and a thrown IO.Error caught through Pinned.handle.
  let v ← Runtime.Pinned.liftIO (α := Nat) (pure 41)
  putP rec "liftValue" (toString v)
  let ltid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "liftTid" (toString ltid)
  let caught ← Runtime.Pinned.handle
    (do
      let _ ← Runtime.Pinned.liftIO (α := Unit) (throw (IO.userError "lift-boom"))
      pure ("no-error" : String))
    (fun err => pure ("caught:" ++ errorKind err ++ ":" ++ errorText err))
  putP rec "liftCaught" caught
  -- Pinned.awaitTask over a gated Task.Sync.Channel.recv completed by a foreign thread.
  let ch ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Nat 1)
  let started ← Runtime.Pinned.liftIO (α := _) Event.new
  let gated : LeanIn.Task.Async (LeanIn.Task.Sync.RecvResult Nat) :=
    ⟨fun k ctx => do
      Event.signal started
      (LeanIn.Task.Sync.Channel.recv ch).step k ctx⟩
  let foreign ← Runtime.Pinned.liftIO (α := _) (IO.asTask (do
      Event.wait started
      let _ ← LeanIn.Task.Sync.Channel.trySend ch 7 (Runtime.sharedPush e)
      pure ()) _root_.Task.Priority.dedicated)
  let beforeTid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  let got ← Runtime.Pinned.awaitTask gated
  let afterTid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "awaitBeforeTid" (toString beforeTid)
  putP rec "awaitAfterTid" (toString afterTid)
  putP rec "awaitValue" (recvValueText got)
  let _ ← Runtime.Pinned.liftIO (α := _) (IO.wait foreign)
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          let pullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
          let sourceTids ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new "")
          let sourceCloseCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
          let source : LeanIn.Net.Tcp.PinnedBodySource := {
            next := do
              let n ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do
                let cur ← get
                set (cur + 1)
                pure (cur + 1))
              let st ← Runtime.Pinned.liftIO (α := Nat) tidNow
              let _ ← Runtime.Pinned.liftIO (α := Unit) (sourceTids.atomically do
                let s ← get
                set (if s.isEmpty then toString st else s ++ "," ++ toString st))
              match n with
              | 1 => pure (.ok (some "ab".toUTF8))
              | 2 => pure (.ok (some "cd".toUTF8))
              | _ => pure (.ok none)
            close := do
              let _ ← Runtime.Pinned.liftIO (α := Unit) (sourceCloseCount.atomically do
                let c ← get
                set (c + 1))
              pure (.ok ())
          }
          let _ready ← Runtime.Pinned.liftIO (α := String)
            (try IO.FS.readFile readyFifo catch _ => pure "missing")
          let progress ← Runtime.Pinned.liftIO (α := String)
            (try IO.FS.readFile progressFile catch _ => pure "missing")
          putP rec "peerProgressBeforePumps" progress
          match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              match ← LeanIn.Net.Tcp.StreamHandle.requestBody h with
              | .error err => putP rec "requestBody" (netText err)
              | .ok _ =>
                  putP rec "requestBody" "ok"
                  let p1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
                  let c1 ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do return (← get))
                  putP rec "pump1" (optWord p1)
                  putP rec "pull1" (toString c1)
                  let p2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
                  let c2 ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do return (← get))
                  putP rec "pump2" (optWord p2)
                  putP rec "pull2" (toString c2)
                  let p3 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
                  let c3 ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do return (← get))
                  putP rec "pump3" (optWord p3)
                  putP rec "pull3" (toString c3)
                  let ptid ← Runtime.Pinned.liftIO (α := Nat) tidNow
                  putP rec "afterPumpTid" (toString ptid)
                  let _ ← Runtime.Pinned.liftIO (α := Unit) (IO.FS.writeFile ⟨readGoFifo⟩ "go\n")
                  match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
                  | .error err => putP rec "responseBody" (netText err)
                  | .ok resp =>
                      putP rec "responseBody" "ok"
                      match ← drainBody resp ByteArray.empty 64 with
                      | .error err => putP rec "responseHex" ("error:" ++ netWord err)
                      | .ok bytes =>
                          putP rec "responseHex" (hexBytes bytes)
                          putP rec "responseLen" (toString bytes.size)
                      let afterEof ← resp.next
                      putP rec "afterEof" (optWord afterEof)
                      let dtid ← Runtime.Pinned.liftIO (α := Nat) tidNow
                      putP rec "afterDrainTid" (toString dtid)
                      let tids ← Runtime.Pinned.liftIO (α := String)
                        (sourceTids.atomically do return (← get))
                      putP rec "sourceTids" tids
                      let sc ← Runtime.Pinned.liftIO (α := Nat)
                        (sourceCloseCount.atomically do return (← get))
                      putP rec "sourceCloseCount" (toString sc)
                      let cr ← LeanIn.Net.Tcp.StreamHandle.close h
                      putP rec "closeStream" (unitWord cr)
                      let sr ← LeanIn.Net.Tcp.ClientSession.close s
                      putP rec "closeSession" (unitWord sr)

-- =================================================================================================
-- PCS2 — wrong-lane typed refusal with owner exchange control
-- =================================================================================================

private def pcs2Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "metric1Tid", "connect",
   "openSession", "openStream", "childTid", "startOn", "cancelKind", "cancelMsg", "responseKind",
   "responseMsg", "pumpKind", "pumpMsg", "ownerPump1", "ownerPump2", "ownerPump3", "ownerReqTid",
   "ownerRespHex", "ownerRespLen", "closeStream", "closeSession"]

private def pcs2Body (rec : Rec) (e : Exec) (port : UInt16) : Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  let m1 ← Runtime.Pinned.liftIO (α := _) (metricTid e 1)
  putP rec "metric0Tid" (optNatText m0)
  putP rec "metric1Tid" (optNatText m1)
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          let pullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
          let chunkSource : LeanIn.Net.Tcp.PinnedBodySource := {
            next := do
              let n ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do
                let cur ← get
                set (cur + 1)
                pure (cur + 1))
              match n with
              | 1 => pure (.ok (some "ab".toUTF8))
              | 2 => pure (.ok (some "cd".toUTF8))
              | _ => pure (.ok none)
            close := pure (.ok ())
          }
          match ← LeanIn.Net.Tcp.ClientSession.openStream s chunkSource with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              let handleCell ← Runtime.Pinned.liftIO (α := _)
                (Std.Mutex.new (some h : Option LeanIn.Net.Tcp.StreamHandle))
              let childBody : Runtime.Pinned Unit := do
                let ctid ← Runtime.Pinned.liftIO (α := Nat) tidNow
                putP rec "childTid" (toString ctid)
                match ← Runtime.Pinned.liftIO
                    (α := Option LeanIn.Net.Tcp.StreamHandle)
                    (handleCell.atomically do return (← get)) with
                | none => putP rec "startOn" "no-handle"
                | some ch =>
                    let rc ← LeanIn.Net.Tcp.StreamHandle.cancel ch
                    putP rec "cancelKind" (unitWord rc)
                    putP rec "cancelMsg" (errMsgOf rc)
                    let rb ← LeanIn.Net.Tcp.StreamHandle.responseBody ch
                    putP rec "responseKind" (bodyWord rb)
                    putP rec "responseMsg" (errMsgOf rb)
                    let rp ← LeanIn.Net.Tcp.StreamHandle.pumpRequest ch
                    putP rec "pumpKind" (optWord rp)
                    putP rec "pumpMsg" (errMsgOf rp)
                    pure ()
              match ← Runtime.Pinned.awaitTask (Runtime.Pinned.startOn e 1 childBody) with
              | .error refusal => putP rec "startOn" ("refused:" ++ refusalText refusal)
              | .ok entry =>
                  let settlement ← Runtime.Pinned.awaitTask (Runtime.PinnedEntry.await entry)
                  putP rec "startOn" (settleText settlement)
              -- Owner affirmative control on the same handle/connection.
              let op1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "ownerPump1" (optWord op1)
              let op2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "ownerPump2" (optWord op2)
              let op3 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "ownerPump3" (optWord op3)
              let otid ← Runtime.Pinned.liftIO (α := Nat) tidNow
              putP rec "ownerReqTid" (toString otid)
              match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
              | .error err => putP rec "ownerRespHex" ("error:" ++ netWord err)
              | .ok resp =>
                  match ← drainBody resp ByteArray.empty 64 with
                  | .error err => putP rec "ownerRespHex" ("error:" ++ netWord err)
                  | .ok bytes =>
                      putP rec "ownerRespHex" (hexBytes bytes)
                      putP rec "ownerRespLen" (toString bytes.size)
              let cr ← LeanIn.Net.Tcp.StreamHandle.close h
              putP rec "closeStream" (unitWord cr)
              let sr ← LeanIn.Net.Tcp.ClientSession.close s
              putP rec "closeSession" (unitWord sr)

-- =================================================================================================
-- PCS3 — backpressure and busy refusals, one chunk per call
-- =================================================================================================

private def pcs3Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "connect", "openSession",
   "openStream", "openStream2", "pumpEntered", "pullBeforeSecond", "pumpSecond", "pump1",
   "pullAfterChild", "finish", "responseBody", "respEntered", "respSecond", "respFirst", "respEof",
   "afterReleaseTid", "closeStream", "closeSession"]

private def pcs3Body (rec : Rec) (e : Exec) (port : UInt16) (replyGoFifo : String) :
    Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  putP rec "metric0Tid" (optNatText m0)
  let entered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let release ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let pullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let source : LeanIn.Net.Tcp.PinnedBodySource := {
    next := do
      let _ ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do
        let cur ← get
        set (cur + 1)
        pure (cur + 1))
      let _ ← chanSendP entered ()
      let rel ← chanRecvP release
      match rel with
      | .value _ => pure (.ok (some "chunk3".toUTF8))
      | .closed  => pure (.error (.closed))
      | .empty   => pure (.error (.io "release empty"))
    close := pure (.ok ())
  }
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
              | .error err => putP rec "openStream2" ("error:" ++ netWord err)
              | .ok _ => putP rec "openStream2" "ok"
              let t1 ← Runtime.Pinned.spawn (LeanIn.Net.Tcp.StreamHandle.pumpRequest h)
              let ent ← chanRecvP entered
              putP rec "pumpEntered" (recvValueText ent)
              let pc1 ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do return (← get))
              putP rec "pullBeforeSecond" (toString pc1)
              let p2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "pumpSecond" (optWord p2)
              chanSendP release ()
              let p1 ← Runtime.Pinned.await t1
              putP rec "pump1" (optWord p1)
              let pc2 ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do return (← get))
              putP rec "pullAfterChild" (toString pc2)
              let fr ← LeanIn.Net.Tcp.StreamHandle.finishRequest h
              putP rec "finish" (unitWord fr)
              let respEntered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
              match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
              | .error err => putP rec "responseBody" ("error:" ++ netWord err)
              | .ok resp =>
                  putP rec "responseBody" "ok"
                  let t2 ← Runtime.Pinned.spawn (do
                    let _ ← Runtime.Pinned.liftIO (α := _)
                      (LeanIn.Task.Sync.Channel.trySend respEntered () (Runtime.sharedPush e))
                    resp.next)
                  let rent ← chanRecvP respEntered
                  putP rec "respEntered" (recvValueText rent)
                  let r2 ← resp.next
                  putP rec "respSecond" (optWord r2)
                  let _ ← Runtime.Pinned.liftIO (α := Unit) (IO.FS.writeFile ⟨replyGoFifo⟩ "go\n")
                  let r1 ← Runtime.Pinned.await t2
                  putP rec "respFirst" (optWord r1)
                  let rEof ← resp.next
                  putP rec "respEof" (optWord rEof)
                  let rtid ← Runtime.Pinned.liftIO (α := Nat) tidNow
                  putP rec "afterReleaseTid" (toString rtid)
                  let cr ← LeanIn.Net.Tcp.StreamHandle.close h
                  putP rec "closeStream" (unitWord cr)
                  let sr ← LeanIn.Net.Tcp.ClientSession.close s
                  putP rec "closeSession" (unitWord sr)

-- =================================================================================================
-- PCS4 — cancel and close lifecycle, idempotence, and post-terminal refusals
-- =================================================================================================

private def pcs4Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "connect", "openSession",
   "openStream", "pumpEntered", "pullBeforeCancel", "cancel1", "cancel2", "closeCountAfterCancel",
   "responseAfterCancel", "pumpAfterCancel", "finishAfterCancel", "requestAfterCancel",
   "openStreamAfterCancel", "closeAfterCancel", "childResult", "closeCountAfterChild",
   "sessionCloseAfterCancel", "arm2Connect", "arm2OpenSession", "arm2OpenStream", "arm2Pump1",
   "arm2Pump2", "arm2ResponseBody", "arm2RespHex", "arm2RespLen", "arm2CloseStream",
   "arm2RequestAfterClose", "arm2PumpAfterClose", "arm2SessionClose"]

private def pcs4Body (rec : Rec) (e : Exec) (port : UInt16) : Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  putP rec "metric0Tid" (optNatText m0)
  let entered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let release ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let pullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let closeCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let source : LeanIn.Net.Tcp.PinnedBodySource := {
    next := do
      let _ ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do
        let cur ← get
        set (cur + 1)
        pure (cur + 1))
      let _ ← chanSendP entered ()
      let rel ← chanRecvP release
      match rel with
      | .value _ => pure (.ok (some "late".toUTF8))
      | .closed  => pure (.error (.closed))
      | .empty   => pure (.error (.io "release empty"))
    close := do
      let _ ← Runtime.Pinned.liftIO (α := Unit) (closeCount.atomically do
        let cur ← get
        set (cur + 1))
      pure (.ok ())
  }
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          match ← LeanIn.Net.Tcp.ClientSession.openStream s source with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              let t1 ← Runtime.Pinned.spawn (LeanIn.Net.Tcp.StreamHandle.pumpRequest h)
              let ent ← chanRecvP entered
              putP rec "pumpEntered" (recvValueText ent)
              let pc1 ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do return (← get))
              putP rec "pullBeforeCancel" (toString pc1)
              let c1 ← LeanIn.Net.Tcp.StreamHandle.cancel h
              putP rec "cancel1" (unitWord c1)
              let c2 ← LeanIn.Net.Tcp.StreamHandle.cancel h
              putP rec "cancel2" (unitWord c2)
              let cc1 ← Runtime.Pinned.liftIO (α := Nat) (closeCount.atomically do return (← get))
              putP rec "closeCountAfterCancel" (toString cc1)
              let rb ← LeanIn.Net.Tcp.StreamHandle.responseBody h
              putP rec "responseAfterCancel" (bodyWord rb)
              let rpC ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "pumpAfterCancel" (optWord rpC)
              let rfC ← LeanIn.Net.Tcp.StreamHandle.finishRequest h
              putP rec "finishAfterCancel" (unitWord rfC)
              let rsC ← LeanIn.Net.Tcp.StreamHandle.requestBody h
              putP rec "requestAfterCancel" (bodyWord rsC)
              let osC ← LeanIn.Net.Tcp.ClientSession.openStream s source
              putP rec "openStreamAfterCancel" (streamWord osC)
              let cr ← LeanIn.Net.Tcp.StreamHandle.close h
              putP rec "closeAfterCancel" (unitWord cr)
              chanSendP release ()
              let childR ← Runtime.Pinned.await t1
              putP rec "childResult" (optWord childR)
              let cc2 ← Runtime.Pinned.liftIO (α := Nat) (closeCount.atomically do return (← get))
              putP rec "closeCountAfterChild" (toString cc2)
              let sr ← LeanIn.Net.Tcp.ClientSession.close s
              putP rec "sessionCloseAfterCancel" (unitWord sr)
              -- Separate clean exchange.
              let pull2 ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
              let cleanSource : LeanIn.Net.Tcp.PinnedBodySource := {
                next := do
                  let n ← Runtime.Pinned.liftIO (α := Nat) (pull2.atomically do
                    let cur ← get
                    set (cur + 1)
                    pure (cur + 1))
                  match n with
                  | 1 => pure (.ok (some "clean".toUTF8))
                  | _ => pure (.ok none)
                close := pure (.ok ())
              }
              match ← Runtime.Pinned.awaitTask
                  (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
              | .error err => putP rec "arm2Connect" (netText err)
              | .ok pc2 =>
                  putP rec "arm2Connect" "ok"
                  match ← LeanIn.Net.Tcp.PinnedClient.openSession pc2 with
                  | .error err => putP rec "arm2OpenSession" (netText err)
                  | .ok s2 =>
                      putP rec "arm2OpenSession" "ok"
                      match ← LeanIn.Net.Tcp.ClientSession.openStream s2 cleanSource with
                      | .error err => putP rec "arm2OpenStream" (netText err)
                      | .ok h2 =>
                          putP rec "arm2OpenStream" "ok"
                          let q1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h2
                          putP rec "arm2Pump1" (optWord q1)
                          let q2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h2
                          putP rec "arm2Pump2" (optWord q2)
                          match ← LeanIn.Net.Tcp.StreamHandle.responseBody h2 with
                          | .error err =>
                              putP rec "arm2ResponseBody" ("error:" ++ netWord err)
                          | .ok resp =>
                              putP rec "arm2ResponseBody" "ok"
                              match ← drainBody resp ByteArray.empty 64 with
                              | .error err => putP rec "arm2RespHex" ("error:" ++ netWord err)
                              | .ok bytes =>
                                  putP rec "arm2RespHex" (hexBytes bytes)
                                  putP rec "arm2RespLen" (toString bytes.size)
                          let cr2 ← LeanIn.Net.Tcp.StreamHandle.close h2
                          putP rec "arm2CloseStream" (unitWord cr2)
                          let rb2 ← LeanIn.Net.Tcp.StreamHandle.requestBody h2
                          putP rec "arm2RequestAfterClose" (bodyWord rb2)
                          let rp2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h2
                          putP rec "arm2PumpAfterClose" (optWord rp2)
                          let sr2 ← LeanIn.Net.Tcp.ClientSession.close s2
                          putP rec "arm2SessionClose" (unitWord sr2)

-- =================================================================================================
-- PCS5 — source error, EOF, and idempotent finish/close
-- =================================================================================================

private def pcs5Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "connect", "openSession",
  "openStream", "pump1", "pump1Msg", "pullCountAfterError", "closeAfterPump", "finish1", "finish2",
  "closeAfterFinish", "pumpAfterFinish", "pullAfterFinish", "responseBody", "responseHex",
  "responseLen", "afterEof", "afterEof2", "responseClose1", "responseClose2",
  "responseNextAfterClose", "closeStream", "postCloseRequestBody", "postCloseResponseBody",
  "postClosePump", "sessionClose", "sessionClose2", "openStreamAfterClose", "armBConnect",
  "armBOpenSession", "armBOpenStream",
   "armBPump1", "armBPump2", "armBResponseBody", "armBRespHex", "armBRespLen", "armBCloseStream",
   "armBCloseSession"]

private def pcs5Body (rec : Rec) (e : Exec) (port : UInt16) : Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  putP rec "metric0Tid" (optNatText m0)
  let errPullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let errCloseCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let badSource : LeanIn.Net.Tcp.PinnedBodySource := {
    next := do
      let _ ← Runtime.Pinned.liftIO (α := Nat) (errPullCount.atomically do
        let cur ← get
        set (cur + 1)
        pure (cur + 1))
      Runtime.Pinned.fail (IO.userError "source-raise")
    close := do
      let _ ← Runtime.Pinned.liftIO (α := Unit) (errCloseCount.atomically do
        let cur ← get
        set (cur + 1))
      pure (.ok ())
  }
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          match ← LeanIn.Net.Tcp.ClientSession.openStream s badSource with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              let pumpr ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "pump1" (optWord pumpr)
              putP rec "pump1Msg" (errMsgOf pumpr)
              let pcn ← Runtime.Pinned.liftIO (α := Nat)
                (errPullCount.atomically do return (← get))
              putP rec "pullCountAfterError" (toString pcn)
              let cc1 ← Runtime.Pinned.liftIO (α := Nat)
                (errCloseCount.atomically do return (← get))
              putP rec "closeAfterPump" (toString cc1)
              let f1 ← LeanIn.Net.Tcp.StreamHandle.finishRequest h
              putP rec "finish1" (unitWord f1)
              let f2 ← LeanIn.Net.Tcp.StreamHandle.finishRequest h
              putP rec "finish2" (unitWord f2)
              let cc2 ← Runtime.Pinned.liftIO (α := Nat)
                (errCloseCount.atomically do return (← get))
              putP rec "closeAfterFinish" (toString cc2)
              let pAfter ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "pumpAfterFinish" (optWord pAfter)
              let pcn2 ← Runtime.Pinned.liftIO (α := Nat)
                (errPullCount.atomically do return (← get))
              putP rec "pullAfterFinish" (toString pcn2)
              match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
              | .error err => putP rec "responseBody" ("error:" ++ netWord err)
              | .ok resp =>
                  putP rec "responseBody" "ok"
                  match ← drainBody resp ByteArray.empty 64 with
                  | .error err => putP rec "responseHex" ("error:" ++ netWord err)
                  | .ok bytes =>
                      putP rec "responseHex" (hexBytes bytes)
                      putP rec "responseLen" (toString bytes.size)
                  let afterEof ← resp.next
                  putP rec "afterEof" (optWord afterEof)
                  let afterEof2 ← resp.next
                  putP rec "afterEof2" (optWord afterEof2)
                  let rc1 ← resp.close
                  putP rec "responseClose1" (unitWord rc1)
                  let rc2 ← resp.close
                  putP rec "responseClose2" (unitWord rc2)
                  let rnc ← resp.next
                  putP rec "responseNextAfterClose" (optWord rnc)
                  let cr ← LeanIn.Net.Tcp.StreamHandle.close h
                  putP rec "closeStream" (unitWord cr)
                  let rbAfter ← LeanIn.Net.Tcp.StreamHandle.requestBody h
                  putP rec "postCloseRequestBody" (bodyWord rbAfter)
                  let rrAfter ← LeanIn.Net.Tcp.StreamHandle.responseBody h
                  putP rec "postCloseResponseBody" (bodyWord rrAfter)
                  let rpAfter ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
                  putP rec "postClosePump" (optWord rpAfter)
                  let sc1 ← LeanIn.Net.Tcp.ClientSession.close s
                  putP rec "sessionClose" (unitWord sc1)
                  let sc2 ← LeanIn.Net.Tcp.ClientSession.close s
                  putP rec "sessionClose2" (unitWord sc2)
                  let osr ← LeanIn.Net.Tcp.ClientSession.openStream s badSource
                  putP rec "openStreamAfterClose"
                    (match osr with | .ok _ => "ok" | .error err => "error:" ++ netWord err)
                  -- Healthy pump/EOF affirmative control on a second connection.
                  let okPull ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
                  let okSource : LeanIn.Net.Tcp.PinnedBodySource := {
                    next := do
                      let n ← Runtime.Pinned.liftIO (α := Nat) (okPull.atomically do
                        let cur ← get
                        set (cur + 1)
                        pure (cur + 1))
                      match n with
                      | 1 => pure (.ok (some "ok5".toUTF8))
                      | _ => pure (.ok none)
                    close := pure (.ok ())
                  }
                  match ← Runtime.Pinned.awaitTask
                      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
                  | .error err => putP rec "armBConnect" (netText err)
                  | .ok pcB =>
                      putP rec "armBConnect" "ok"
                      match ← LeanIn.Net.Tcp.PinnedClient.openSession pcB with
                      | .error err => putP rec "armBOpenSession" (netText err)
                      | .ok sB =>
                          putP rec "armBOpenSession" "ok"
                          match ← LeanIn.Net.Tcp.ClientSession.openStream sB okSource with
                          | .error err => putP rec "armBOpenStream" (netText err)
                          | .ok hB =>
                              putP rec "armBOpenStream" "ok"
                              let b1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest hB
                              putP rec "armBPump1" (optWord b1)
                              let b2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest hB
                              putP rec "armBPump2" (optWord b2)
                              match ← LeanIn.Net.Tcp.StreamHandle.responseBody hB with
                              | .error err =>
                                  putP rec "armBResponseBody" ("error:" ++ netWord err)
                              | .ok respB =>
                                  putP rec "armBResponseBody" "ok"
                                  match ← drainBody respB ByteArray.empty 64 with
                                  | .error err =>
                                      putP rec "armBRespHex" ("error:" ++ netWord err)
                                  | .ok bytes =>
                                      putP rec "armBRespHex" (hexBytes bytes)
                                      putP rec "armBRespLen" (toString bytes.size)
                              let cb ← LeanIn.Net.Tcp.StreamHandle.close hB
                              putP rec "armBCloseStream" (unitWord cb)
                              let sb ← LeanIn.Net.Tcp.ClientSession.close sB
                              putP rec "armBCloseSession" (unitWord sb)

-- =================================================================================================
-- PCS6 — Pinned bridge verbs across owner-lane await, cancellation, and closed connection
-- =================================================================================================

private def pcs6Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "metric1Tid",
   "liftValue", "liftCaught", "startOn", "childTid", "awaitContTid", "awaitValue",
   "awaitOwnerTidAfter", "awaitEntry", "streamConnect", "streamOpenSession", "streamOpenStream",
   "streamPump1", "streamPump2", "streamRespHex", "streamRespLen", "streamClose", "sessionClose",
   "cancelEntered", "cancelSettlement", "afterCancelTid", "closedLift"]

private def pcs6Body (rec : Rec) (e : Exec) (pc : Runtime.PinnedConn) (port : UInt16) :
    Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  let m1 ← Runtime.Pinned.liftIO (α := _) (metricTid e 1)
  putP rec "metric0Tid" (optNatText m0)
  putP rec "metric1Tid" (optNatText m1)
  -- Pinned.liftIO value and a thrown IO.Error caught through Pinned.handle.
  let v ← Runtime.Pinned.liftIO (α := Nat) (pure 7)
  putP rec "liftValue" (toString v)
  let caught ← Runtime.Pinned.handle
    (do
      let _ ← Runtime.Pinned.liftIO (α := Unit) (throw (IO.userError "bridge-lift-boom"))
      pure ("no-error" : String))
    (fun err => pure ("caught:" ++ errorKind err ++ ":" ++ errorText err))
  putP rec "liftCaught" caught
  -- Pinned.awaitTask over a gated Channel.recv resumed by a worker-1 startOn child.
  let entered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let go ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let ch ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Nat 1)
  let workerChild : Runtime.Pinned Unit := do
    let _ ← chanRecvP go
    let ctid ← Runtime.Pinned.liftIO (α := Nat) tidNow
    putP rec "childTid" (toString ctid)
    let _ ← chanSendP ch 42
    pure ()
  match ← Runtime.Pinned.awaitTask (Runtime.Pinned.startOn e 1 workerChild) with
  | .error refusal => putP rec "startOn" ("refused:" ++ refusalText refusal)
  | .ok entry =>
      putP rec "startOn" "started"
      let waitTask ← Runtime.Pinned.spawn (do
        let _ ← chanSendP entered ()
        let got ← Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.recv ch)
        let contTid ← Runtime.Pinned.liftIO (α := Nat) tidNow
        putP rec "awaitContTid" (toString contTid)
        putP rec "awaitValue" (recvValueText got))
      let _ ← chanRecvP entered
      chanSendP go ()
      let _ ← Runtime.Pinned.await waitTask
      let afterTid ← Runtime.Pinned.liftIO (α := Nat) tidNow
      putP rec "awaitOwnerTidAfter" (toString afterTid)
      let settlement ← Runtime.Pinned.awaitTask (Runtime.PinnedEntry.await entry)
      putP rec "awaitEntry" (settleText settlement)
      -- Owner-gated PinnedClient/stream operation after the awaitTask, with real loopback bytes.
      match ← Runtime.Pinned.awaitTask
          (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
      | .error err => putP rec "streamConnect" (netText err)
      | .ok pc2 =>
          putP rec "streamConnect" "ok"
          match ← LeanIn.Net.Tcp.PinnedClient.openSession pc2 with
          | .error err => putP rec "streamOpenSession" (netText err)
          | .ok s2 =>
              putP rec "streamOpenSession" "ok"
              let srcPull ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
              let source6 : LeanIn.Net.Tcp.PinnedBodySource := {
                next := do
                  let n ← Runtime.Pinned.liftIO (α := Nat) (srcPull.atomically do
                    let cur ← get
                    set (cur + 1)
                    pure (cur + 1))
                  match n with
                  | 1 => pure (.ok (some "pcs6".toUTF8))
                  | _ => pure (.ok none)
                close := pure (.ok ())
              }
              match ← LeanIn.Net.Tcp.ClientSession.openStream s2 source6 with
              | .error err => putP rec "streamOpenStream" (netText err)
              | .ok h2 =>
                  putP rec "streamOpenStream" "ok"
                  let sp1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h2
                  putP rec "streamPump1" (optWord sp1)
                  let sp2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h2
                  putP rec "streamPump2" (optWord sp2)
                  match ← LeanIn.Net.Tcp.StreamHandle.responseBody h2 with
                  | .error err => putP rec "streamRespHex" ("error:" ++ netWord err)
                  | .ok resp2 =>
                      match ← drainBody resp2 ByteArray.empty 64 with
                      | .error err => putP rec "streamRespHex" ("error:" ++ netWord err)
                      | .ok bytes =>
                          putP rec "streamRespHex" (hexBytes bytes)
                          putP rec "streamRespLen" (toString bytes.size)
                  let scr ← LeanIn.Net.Tcp.StreamHandle.close h2
                  putP rec "streamClose" (unitWord scr)
                  let ssc ← LeanIn.Net.Tcp.ClientSession.close s2
                  putP rec "sessionClose" (unitWord ssc)
      -- Outer cancellation of a parked Pinned child settles and the owner continues.
      let neverCh ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
      let cancelEntered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
      let cancelChild ← Runtime.Pinned.spawn (do
        let _ ← chanSendP cancelEntered ()
        let _ ← Runtime.Pinned.awaitTask (LeanIn.Task.Sync.Channel.recv neverCh)
        pure ())
      let ce ← chanRecvP cancelEntered
      putP rec "cancelEntered" (recvValueText ce)
      let _ ← Runtime.Pinned.cancel cancelChild (IO.userError "bridge-cancel")
      let cancelSettlement ← Runtime.Pinned.handle
        (do
          let _ ← Runtime.Pinned.await cancelChild
          pure ("completed" : String))
        (fun err => pure ("caught:" ++ errorKind err ++ ":" ++ errorText err))
      putP rec "cancelSettlement" cancelSettlement
      let afterCancelTid ← Runtime.Pinned.liftIO (α := Nat) tidNow
      putP rec "afterCancelTid" (toString afterCancelTid)
      -- Closing the accepted connection makes PinnedConn.close followed by liftIO refuse connClosed.
      putP rec "closedLift" "refused"
      let _ ← LeanIn.Runtime.PinnedConn.close pc
      let afterClose ← Runtime.Pinned.handle
        (do
          let _ ← Runtime.Pinned.liftIO (α := Unit) (pure ())
          pure ("no-refusal" : String))
        (fun err => do
          if LeanIn.Runtime.isConnClosed err then pure ("refused" : String)
          else throw (IO.userError ("closed-lift-wrong:" ++ errorKind err ++ ":" ++ errorText err)))
      match afterClose with
      | "refused" => pure ()
      | other => throw (IO.userError ("closed-lift-unexpected:" ++ other))

-- =================================================================================================
-- PCS7 — request/response source wrappers: foreign refusal, busy, cancelled, and closed
-- =================================================================================================

private def pcs7Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "metric1Tid", "connect",
   "openSession", "openStream", "requestBody", "startOn", "childTid", "foreignKind",
   "foreignMsg", "pump1", "pullAfterPump1", "pumpEntered", "pullBeforeBusy", "busyNext",
   "pump2", "pullAfterPump2", "finish", "responseBody", "responseHex", "responseLen",
   "closeStream", "postCloseNext", "cancelOpenStream", "cancelRequestBody", "cancel1",
   "cancel2", "cancelNext", "cancelClose", "sessionClose"]

private def pcs7Body (rec : Rec) (e : Exec) (port : UInt16) : Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  let m1 ← Runtime.Pinned.liftIO (α := _) (metricTid e 1)
  putP rec "metric0Tid" (optNatText m0)
  putP rec "metric1Tid" (optNatText m1)
  let entered ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let release ← Runtime.Pinned.liftIO (α := _) (LeanIn.Task.Sync.Channel.new Unit 1)
  let pullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let source7 : LeanIn.Net.Tcp.PinnedBodySource := {
    next := do
      let n ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do
        let cur ← get
        set (cur + 1)
        pure (cur + 1))
      match n with
      | 1 => pure (.ok (some "a1".toUTF8))
      | 2 =>
          let _ ← chanSendP entered ()
          let rel ← chanRecvP release
          match rel with
          | .value _ => pure (.ok (some "b2".toUTF8))
          | .closed  => pure (.error (.closed))
          | .empty   => pure (.error (.io "release empty"))
      | _ => pure (.ok none)
    close := pure (.ok ())
  }
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          match ← LeanIn.Net.Tcp.ClientSession.openStream s source7 with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              match ← LeanIn.Net.Tcp.StreamHandle.requestBody h with
              | .error err => putP rec "requestBody" (netText err)
              | .ok src =>
                  putP rec "requestBody" "ok"
                  -- Foreign worker-1 child calling the previously obtained request source next.
                  match ← Runtime.Pinned.awaitTask (Runtime.Pinned.startOn e 1 (do
                      let ctid ← Runtime.Pinned.liftIO (α := Nat) tidNow
                      putP rec "childTid" (toString ctid)
                      let r ← src.next
                      putP rec "foreignKind" (optWord r)
                      putP rec "foreignMsg" (errMsgOf r)
                      pure ())) with
                  | .error refusal => putP rec "startOn" ("refused:" ++ refusalText refusal)
                  | .ok entry =>
                      let settlement ← Runtime.Pinned.awaitTask (Runtime.PinnedEntry.await entry)
                      putP rec "startOn" (settleText settlement)
                      -- Owner affirmative control: the wrapper still pulls on the owner lane.
                      let p1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
                      putP rec "pump1" (optWord p1)
                      let pc1 ← Runtime.Pinned.liftIO (α := Nat)
                        (pullCount.atomically do return (← get))
                      putP rec "pullAfterPump1" (toString pc1)
                      -- Gated second pull: spawned pump parks, owner source next refuses busy.
                      let tBusy ← Runtime.Pinned.spawn (LeanIn.Net.Tcp.StreamHandle.pumpRequest h)
                      let ent ← chanRecvP entered
                      putP rec "pumpEntered" (recvValueText ent)
                      let pc2 ← Runtime.Pinned.liftIO (α := Nat)
                        (pullCount.atomically do return (← get))
                      putP rec "pullBeforeBusy" (toString pc2)
                      let bn ← src.next
                      putP rec "busyNext" (optWord bn)
                      chanSendP release ()
                      let p2 ← Runtime.Pinned.await tBusy
                      putP rec "pump2" (optWord p2)
                      let pc3 ← Runtime.Pinned.liftIO (α := Nat)
                        (pullCount.atomically do return (← get))
                      putP rec "pullAfterPump2" (toString pc3)
                      let fr ← LeanIn.Net.Tcp.StreamHandle.finishRequest h
                      putP rec "finish" (unitWord fr)
                      match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
                      | .error err =>
                          putP rec "responseBody" ("error:" ++ netWord err)
                      | .ok resp =>
                          putP rec "responseBody" "ok"
                          match ← drainBody resp ByteArray.empty 64 with
                          | .error err =>
                              putP rec "responseHex" ("error:" ++ netWord err)
                          | .ok bytes =>
                              putP rec "responseHex" (hexBytes bytes)
                              putP rec "responseLen" (toString bytes.size)
                      let cr ← LeanIn.Net.Tcp.StreamHandle.close h
                      putP rec "closeStream" (unitWord cr)
                      -- After clean stream close the request source wrapper refuses closed.
                      let pcn ← src.next
                      putP rec "postCloseNext" (optWord pcn)
                      -- Cancel arm on the same session: a fresh stream's wrapper refuses cancelled.
                      let source7b : LeanIn.Net.Tcp.PinnedBodySource := {
                        next := pure (.ok none),
                        close := pure (.ok ())
                      }
                      match ← LeanIn.Net.Tcp.ClientSession.openStream s source7b with
                      | .error err =>
                          putP rec "cancelOpenStream" ("error:" ++ netWord err)
                      | .ok h2 =>
                          putP rec "cancelOpenStream" "ok"
                          match ← LeanIn.Net.Tcp.StreamHandle.requestBody h2 with
                          | .error err =>
                              putP rec "cancelRequestBody" ("error:" ++ netWord err)
                          | .ok src2 =>
                              putP rec "cancelRequestBody" "ok"
                              let c1 ← LeanIn.Net.Tcp.StreamHandle.cancel h2
                              putP rec "cancel1" (unitWord c1)
                              let c2 ← LeanIn.Net.Tcp.StreamHandle.cancel h2
                              putP rec "cancel2" (unitWord c2)
                              let cn ← src2.next
                              putP rec "cancelNext" (optWord cn)
                              let cc ← src2.close
                              putP rec "cancelClose" (unitWord cc)
                              let scl ← LeanIn.Net.Tcp.ClientSession.close s
                              putP rec "sessionClose" (unitWord scl)

-- =================================================================================================
-- PCS8 — clean stream close releases the active slot; dirty close tears down the connection
-- =================================================================================================

private def pcs8Keys : List String :=
  ["route", "handlerError", "done", "handlerTid", "metric0Tid", "connect", "openSession",
   "openStream", "pump1", "pump2", "responseBody", "responseHex", "responseLen", "closeStream",
   "postCloseRequestBody", "postCloseResponseBody", "openStream2", "dirtyClose",
   "openStreamAfterDirty", "sessionClose", "sessionClose2"]

private def pcs8Body (rec : Rec) (e : Exec) (port : UInt16) : Runtime.Pinned Unit := do
  let tid ← Runtime.Pinned.liftIO (α := Nat) tidNow
  putP rec "handlerTid" (toString tid)
  let m0 ← Runtime.Pinned.liftIO (α := _) (metricTid e 0)
  putP rec "metric0Tid" (optNatText m0)
  let pullCount ← Runtime.Pinned.liftIO (α := _) (Std.Mutex.new (0 : Nat))
  let source8 : LeanIn.Net.Tcp.PinnedBodySource := {
    next := do
      let n ← Runtime.Pinned.liftIO (α := Nat) (pullCount.atomically do
        let cur ← get
        set (cur + 1)
        pure (cur + 1))
      match n with
      | 1 => pure (.ok (some "pcs8".toUTF8))
      | _ => pure (.ok none)
    close := pure (.ok ())
  }
  match ← Runtime.Pinned.awaitTask
      (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port)) with
  | .error err => putP rec "connect" (netText err)
  | .ok pc =>
      putP rec "connect" "ok"
      match ← LeanIn.Net.Tcp.PinnedClient.openSession pc with
      | .error err => putP rec "openSession" (netText err)
      | .ok s =>
          putP rec "openSession" "ok"
          match ← LeanIn.Net.Tcp.ClientSession.openStream s source8 with
          | .error err => putP rec "openStream" (netText err)
          | .ok h =>
              putP rec "openStream" "ok"
              let p1 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "pump1" (optWord p1)
              let p2 ← LeanIn.Net.Tcp.StreamHandle.pumpRequest h
              putP rec "pump2" (optWord p2)
              match ← LeanIn.Net.Tcp.StreamHandle.responseBody h with
              | .error err => putP rec "responseBody" ("error:" ++ netWord err)
              | .ok resp =>
                  putP rec "responseBody" "ok"
                  match ← drainBody resp ByteArray.empty 64 with
                  | .error err => putP rec "responseHex" ("error:" ++ netWord err)
                  | .ok bytes =>
                      putP rec "responseHex" (hexBytes bytes)
                      putP rec "responseLen" (toString bytes.size)
              let cr ← LeanIn.Net.Tcp.StreamHandle.close h
              putP rec "closeStream" (unitWord cr)
              let rbAfter ← LeanIn.Net.Tcp.StreamHandle.requestBody h
              putP rec "postCloseRequestBody" (bodyWord rbAfter)
              let rrAfter ← LeanIn.Net.Tcp.StreamHandle.responseBody h
              putP rec "postCloseResponseBody" (bodyWord rrAfter)
              match ← LeanIn.Net.Tcp.ClientSession.openStream s source8 with
              | .error err =>
                  putP rec "openStream2" ("error:" ++ netWord err)
              | .ok h2 =>
                  putP rec "openStream2" "ok"
                  let dc ← LeanIn.Net.Tcp.StreamHandle.close h2
                  putP rec "dirtyClose" (unitWord dc)
                  match ← LeanIn.Net.Tcp.ClientSession.openStream s source8 with
                  | .error err =>
                      putP rec "openStreamAfterDirty" ("error:" ++ netWord err)
                  | .ok _ => putP rec "openStreamAfterDirty" "ok"
                  let sc1 ← LeanIn.Net.Tcp.ClientSession.close s
                  putP rec "sessionClose" (unitWord sc1)
                  let sc2 ← LeanIn.Net.Tcp.ClientSession.close s
                  putP rec "sessionClose2" (unitWord sc2)

-- --- dispatch ------------------------------------------------------------------------------------

private def parsePort (s : String) : UInt16 := (s.toNat?.getD 0).toUInt16

private def dispatch (args : List String) : IO UInt32 := do
  match args with
  | ["PCS1", portS, groupPortFile, readyFifo, readGoFifo, progressFile] =>
      let keys := pcs1Keys
      let rec ← Rec.new keys
      runScenario "PCS1" 1 1 rec keys groupPortFile fun e _ =>
        pcs1Body rec e (parsePort portS) readyFifo readGoFifo progressFile
  | ["PCS2", portS, groupPortFile] =>
      let keys := pcs2Keys
      let rec ← Rec.new keys
      runScenario "PCS2" 2 2 rec keys groupPortFile fun e _ =>
        pcs2Body rec e (parsePort portS)
  | ["PCS3", portS, groupPortFile, replyGoFifo] =>
      let keys := pcs3Keys
      let rec ← Rec.new keys
      runScenario "PCS3" 1 1 rec keys groupPortFile fun e _ =>
        pcs3Body rec e (parsePort portS) replyGoFifo
  | ["PCS4", portS, groupPortFile] =>
      let keys := pcs4Keys
      let rec ← Rec.new keys
      runScenario "PCS4" 1 1 rec keys groupPortFile fun e _ =>
        pcs4Body rec e (parsePort portS)
  | ["PCS5", portS, groupPortFile] =>
      let keys := pcs5Keys
      let rec ← Rec.new keys
      runScenario "PCS5" 1 1 rec keys groupPortFile fun e _ =>
        pcs5Body rec e (parsePort portS)
  | ["PCS6", portS, groupPortFile] =>
      let keys := pcs6Keys
      let rec ← Rec.new keys
      runScenario "PCS6" 2 2 rec keys groupPortFile fun e pc =>
        pcs6Body rec e pc (parsePort portS)
  | ["PCS7", portS, groupPortFile] =>
      let keys := pcs7Keys
      let rec ← Rec.new keys
      runScenario "PCS7" 2 2 rec keys groupPortFile fun e _ =>
        pcs7Body rec e (parsePort portS)
  | ["PCS8", portS, groupPortFile] =>
      let keys := pcs8Keys
      let rec ← Rec.new keys
      runScenario "PCS8" 1 1 rec keys groupPortFile fun e _ =>
        pcs8Body rec e (parsePort portS)
  | _ =>
      IO.eprintln "usage: pinned-client-streaming-contract PCS1..PCS8 <args>"
      pure 2

end PinnedClientStreamingContract

open PinnedClientStreamingContract

public def main (args : List String) : IO UInt32 := do
  try
    dispatch args
  catch err =>
    IO.eprintln s!"setup: {err}"
    pure 2
