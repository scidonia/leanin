module

import Std
import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Leaf
import LeanIn.Runtime.LaneHandoff.Core
import LeanIn.Runtime.LaneHandoff.Spsc
import LeanIn.Runtime.LaneHandoff.Mpsc
import LeanIn.Sched.Executor
import LeanIn.Task.Basic
import LeanIn.Task.Error

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.LaneHandoff
open LeanIn.Sched
open LeanIn.Task

namespace LaneIntegration

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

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

private def Rec.new : IO Rec := do
  let m ← Std.Mutex.new ([] : List (String × String))
  pure { m := m }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  r.m.atomically do
    set ((k, v) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def rowLine (r : Rec) (head : String) (keys : List String) : IO String := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    line := line ++ "|" ++ k ++ "=" ++ v
  pure line

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def boolText (b : Bool) : String := if b then "true" else "false"

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def seqText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private def optionNatText (x : Option Nat) : String :=
  match x with
  | some n => s!"some {n}"
  | none   => "none"

private def wakeRouteText : WakeRouteKind → String
  | .pinned   => "pinned"
  | .shared   => "shared"
  | .external => "external"

private def refusalText : WakeRefusal → String
  | .wrongOwner      => "wrongOwner"
  | .alreadyAttached => "alreadyAttached"
  | .stopped         => "stopped"
  | .invalidWorker   => "invalidWorker"
  | .closed          => "closed"

private def ownerReadyText : OwnerReady → String
  | .work   => "work"
  | .sealed => "sealed"
  | .closed => "closed"

private def offerText : OfferOutcome → String
  | .accepted => "accepted"
  | .full     => "full"
  | .closed   => "closed"

private def batchText {α : Type} (b : BatchOutcome α) : String :=
  match b with
  | .batch _ => "batch"
  | .empty   => "empty"
  | .closed  => "closed"

private def takeNatBatch (q : @& Mpsc) (max : Nat) : IO (List Nat) := do
  match ← Mpsc.takeDataBatch (α := Nat) q max with
  | .batch items => pure items
  | .empty       => pure []
  | .closed      => pure []

private def spscArmText : SpscArm → String
  | .armed      => "armed"
  | .drain      => "drain"
  | .closed     => "closed"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def spscOfferText : SpscOffer → String
  | .accepted   => "accepted"
  | .full       => "full"
  | .closed     => "closed"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def spscDispatchText : SpscWakeDispatch → String
  | .noWake       => "noWake"
  | .ownerAccepted => "ownerAccepted"
  | .ownerRefused  => "ownerRefused"
  | .noOwnerRoute  => "noOwnerRoute"
  | .wrongOwner    => "wrongOwner"
  | .wakeFailed    => "wakeFailed"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def errorText (e : IO.Error) : String :=
  match e with
  | .userError msg => msg
  | _              => toString e

private def eIO {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def eBase {α : Type} (act : BaseIO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO (do let v ← act; pure v))

private def aIO {α : Type} (act : IO α) : Task.Async α :=
  Task.Async.ofIO act

private def aBase {α : Type} (act : BaseIO α) : Task.Async α :=
  Task.Async.ofIO (do let v ← act; pure v)

private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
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

private def attemptRun {α : Type}
    (call : Runtime.Pinned (Except IO.Error α)) :
    Runtime.Pinned (Except IO.Error (Except IO.Error α)) :=
  Runtime.Pinned.handle (do
      let r ← call
      pure (.ok r))
    (fun err => pure (.error err))

private def runChannelText {α : Type} : Except IO.Error (Except IO.Error α) → String
  | .ok (.ok _)     => "ok"
  | .ok (.error _)  => "closed"
  | .error _        => "error"

private def admissionText : Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private partial def waitUntil (pred : IO Bool) : IO Unit := do
  if ← pred then pure ()
  else waitUntil pred

private def metricTids (e : Runtime.Executor 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def carrierSnapRow (e : Runtime.Executor 256) (worker : Nat) : IO Sched.CarrierSnapshot := do
  let rows ← e.carrierSnapshots
  match rows.find? (fun r => r.workerIndex == worker) with
  | some r => pure r
  | none   => throw (IO.userError s!"no carrier snapshot for worker {worker}")

private def loopRow (c : Runtime.Carriers 256) (worker : Nat) : IO Runtime.CarrierLoopObservation := do
  let rows ← c.loopObservations
  match rows.find? (fun r => r.workerIndex == worker) with
  | some r => pure r
  | none   => throw (IO.userError s!"no loop observation for worker {worker}")

private def startRoute (e : Runtime.Executor 256) (carriers : Nat) (tag : String)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit) :
    IO (_root_.Task (Except IO.Error (Except IO.Error Unit))) := do
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) carriers
        (Runtime.loopback 0) (some 1) true announce body
      pure outcome) _root_.Task.Priority.dedicated
  Event.wait addrEv
  let some addr ← addrCell.atomically do pure (← get)
    | throw (IO.userError s!"lane-integration: route {tag} published no address")
  say s!"li|ready{tag}={addr}"
  pure server

private def dropConn (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  Runtime.PinnedConn.close pc

private def countInc (cell : Std.Mutex Nat) : IO Unit := do
  cell.atomically do modify (fun n => n + 1)

private def readCount (cell : Std.Mutex Nat) : IO Nat := do
  cell.atomically do pure (← get)

-- =====================================================================================================
-- LI1 — pinned connection owner-lane wake adapter
-- =====================================================================================================

private def li1Scenario (rec : Rec) : IO Unit := do
  let e0 ← Runtime.Executor.newMetered 256 2
  let e1 ← Runtime.Executor.newMetered 256 2
  let pcACell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let pcBCell ← Std.Mutex.new (none : Option Runtime.PinnedConn)
  let reg2Cell ← Std.Mutex.new (none : Option WakeRegistration)
  let qPreCell ← Std.Mutex.new (none : Option Mpsc)
  let qArmCell ← Std.Mutex.new (none : Option Mpsc)
  let qRefCell ← Std.Mutex.new (none : Option Mpsc)
  let itemCount ← Std.Mutex.new (0 : Nat)
  let wakeCount ← Std.Mutex.new (0 : Nat)
  let refResumedCell ← Std.Mutex.new (0 : Nat)
  let pcAStored ← Event.new
  let pcBStored ← Event.new
  let step1Done ← Event.new
  let startB ← Event.new
  let bDone ← Event.new
  let qPreReady ← Event.new
  let preOffered ← Event.new
  let qArmReady ← Event.new
  let armDone ← Event.new
  let qRefReady ← Event.new
  let refBodyDone ← Event.new
  let token0 := Sched.Executor.ownerToken e0
  let token1 := Sched.Executor.ownerToken e1

  let bodyA : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
    ownerIO pc do
      pcACell.atomically do set (some pc)
      Event.signal pcAStored
    let attach1 ← Runtime.PinnedConn.attachWake pc
    match attach1 with
    | .refused reason =>
        ownerIO pc (rec.put "ownAttach" ("refused:" ++ refusalText reason))
    | .attached reg =>
        let rk ← ownerIO pc (do let v ← reg.routeKind; pure v)
        let ow ← ownerIO pc (do let v ← reg.ownerWorker?; pure v)
        let m0 ← ownerIO pc (do let v ← reg.matchesOwner token0 0; pure v)
        let m1 ← ownerIO pc (do let v ← reg.matchesOwner token0 1; pure v)
        let m2 ← ownerIO pc (do let v ← reg.matchesOwner token1 0; pure v)
        let cl0 ← ownerIO pc (do let v ← reg.isClosed; pure v)
        ownerIO pc do
          rec.put "ownAttach" "attached"
          rec.put "routeKind" (wakeRouteText rk)
          rec.put "ownerWorker?" (optionNatText ow)
          rec.put "matchE0W0" (boolText m0)
          rec.put "matchE0W1" (boolText m1)
          rec.put "matchE1W0" (boolText m2)
          rec.put "isClosedBefore" (boolText cl0)
        let attachDup ← Runtime.PinnedConn.attachWake pc
        let dupText := match attachDup with
          | .attached _ => "attached"
          | .refused reason => refusalText reason
        ownerIO pc do
          rec.put "duplicateAttach" dupText
          Event.signal step1Done
        ownerIO pc (Event.wait bDone)
        -- Step 3: close/reattach and stale slot
        ownerIO pc (WakeRegistration.close reg)
        let clAfter ← ownerIO pc (do let v ← reg.isClosed; pure v)
        let postClose ← ownerIO pc do
          match reg.target.ownerPush with
          | some push =>
              let before ← readCount itemCount
              let adm ← push (Task.Item.ofAction (countInc itemCount))
              let after ← readCount itemCount
              pure (admissionText adm, after - before)
          | none => pure ("noPush", 999)
        let fallbackDelta ← ownerIO pc do
          let before ← readCount itemCount
          reg.target.fallback (Task.Item.ofAction (countInc itemCount))
          let after ← readCount itemCount
          pure (after - before)
        ownerIO pc do
          rec.put "isClosedAfter" (boolText clAfter)
          rec.put "postClosePush" postClose.1
          rec.put "postCloseItemDelta" (toString postClose.2)
          rec.put "fallbackItemDelta" (toString fallbackDelta)
        let attach2 ← Runtime.PinnedConn.attachWake pc
        match attach2 with
        | .refused reason =>
            ownerIO pc (rec.put "reattach" ("refused:" ++ refusalText reason))
        | .attached reg2 =>
            let rk2 ← ownerIO pc (do let v ← reg2.routeKind; pure v)
            let ow2 ← ownerIO pc (do let v ← reg2.ownerWorker?; pure v)
            let m20 ← ownerIO pc (do let v ← reg2.matchesOwner token0 0; pure v)
            let cl20 ← ownerIO pc (do let v ← reg2.isClosed; pure v)
            ownerIO pc do
              reg2Cell.atomically do set (some reg2)
              rec.put "reattach" "attached"
              rec.put "reattachRoute" (wakeRouteText rk2)
              rec.put "reattachOwner" (optionNatText ow2)
              rec.put "reattachMatch" (boolText m20)
              rec.put "reg2ClosedBefore" (boolText cl20)
            -- stale close of reg while reg2 live
            ownerIO pc (WakeRegistration.close reg)
            let attachStale ← Runtime.PinnedConn.attachWake pc
            let staleText := match attachStale with
              | .attached _ => "attached"
              | .refused reason => refusalText reason
            let reg2Push ← ownerIO pc do
              match reg2.target.ownerPush with
              | some push => push (Task.Item.ofAction (pure ()))
              | none => pure .refused
            ownerIO pc do
              rec.put "staleAttach" staleText
              rec.put "reg2Push" (admissionText reg2Push)
            -- Step 4: publish-before-arm queue
            let qPre ← ownerIO pc (Mpsc.new 4 4)
            ownerIO pc (Mpsc.attachOwner qPre reg2.target)
            ownerIO pc do
              qPreCell.atomically do set (some qPre)
              Event.signal qPreReady
              Event.wait preOffered
            let preBody : Runtime.PinnedConn → Task.EAsync IO.Error Unit := fun _ => do
              let preOwnerTid ← eIO (do let t ← IO.getTID; pure t)
              let preArmedBefore ← eBase (Mpsc.ownerArmed qPre)
              let ready ← Task.EAsync.ofAsync (Mpsc.awaitOwner qPre)
              let preResumedTid ← eIO (do let t ← IO.getTID; pure t)
              let drained ← eIO (takeNatBatch qPre 8)
              let _ ← eIO (do let v ← Mpsc.settleInFlight qPre drained.length; pure v)
              let inflight ← eBase (Mpsc.inFlight qPre)
              let dc ← eBase (Mpsc.dataCount qPre)
              let refused ← eBase (Mpsc.ownerWakeRefusedCount qPre)
              eIO (rec.put "preOwnerTid" (toString preOwnerTid.toNat))
              eIO (rec.put "preResumedTid" (toString preResumedTid.toNat))
              eIO (rec.put "preArmedBefore" (if preArmedBefore then "1" else "0"))
              eIO (rec.put "preAwait" (ownerReadyText ready))
              eIO (rec.put "drainedPre" (seqText drained))
              eIO (rec.put "preSettleCount" (toString drained.length))
              eIO (rec.put "preInFlightAfter" (toString inflight.toNat))
              eIO (rec.put "preDataAfter" (toString dc.toNat))
              eIO (rec.put "preWakeRefused" (toString refused.toNat))
            let preRes ← attemptRun ((Runtime.PinnedConn.route pc).run preBody)
            ownerIO pc (rec.put "preRun" (runChannelText preRes))
            -- Step 5: arm-before-wait queue
            let qArm ← ownerIO pc (Mpsc.new 8 4)
            ownerIO pc (Mpsc.attachOwner qArm reg2.target)
            ownerIO pc do
              qArmCell.atomically do set (some qArm)
              Event.signal qArmReady
            let armBody : Runtime.PinnedConn → Task.EAsync IO.Error Unit := fun _ => do
              let preTid ← eIO (do let t ← IO.getTID; pure t)
              let ready ← Task.EAsync.ofAsync (Mpsc.awaitOwner qArm)
              let postTid ← eIO (do let t ← IO.getTID; pure t)
              let drained ← eIO (takeNatBatch qArm 8)
              let _ ← eIO (do let v ← Mpsc.settleInFlight qArm drained.length; pure v)
              let inflight ← eBase (Mpsc.inFlight qArm)
              let refused ← eBase (Mpsc.ownerWakeRefusedCount qArm)
              let armedAfter ← eBase (Mpsc.ownerArmed qArm)
              eIO (rec.put "armPreTid" (toString preTid.toNat))
              eIO (rec.put "armPostTid" (toString postTid.toNat))
              eIO (rec.put "armAwait" (ownerReadyText ready))
              eIO (rec.put "drainedArm" (seqText drained))
              eIO (rec.put "armSettleCount" (toString drained.length))
              eIO (rec.put "armInFlightAfter" (toString inflight.toNat))
              eIO (rec.put "armWakeRefused" (toString refused.toNat))
              eIO (rec.put "armArmedAfter" (if armedAfter then "1" else "0"))
              eIO (Event.signal armDone)
            let armRes ← attemptRun ((Runtime.PinnedConn.route pc).run armBody)
            ownerIO pc (rec.put "armRun" (runChannelText armRes))
            -- Step 6: fresh queue, arm, close registration, refused offer, then stop
            let qRef ← ownerIO pc (Mpsc.new 4 4)
            ownerIO pc (Mpsc.attachOwner qRef reg2.target)
            ownerIO pc do
              qRefCell.atomically do set (some qRef)
              Event.signal qRefReady
            let refBody : Runtime.PinnedConn → Task.EAsync IO.Error Unit := fun _ => do
              let preTid ← eIO (do let t ← IO.getTID; pure t)
              let ready ← Task.EAsync.ofAsync (Mpsc.awaitOwner qRef)
              let postTid ← eIO (do let t ← IO.getTID; pure t)
              eIO (refResumedCell.atomically do set 1)
              eIO (rec.put "refPreTid" (toString preTid.toNat))
              eIO (rec.put "refPostTid" (toString postTid.toNat))
              eIO (rec.put "refAwait" (ownerReadyText ready))
              eIO (Event.signal refBodyDone)
            let _ ← attemptRun ((Runtime.PinnedConn.route pc).run refBody)
            let stopAttach ← Runtime.PinnedConn.attachWake pc
            let stopAttachText := match stopAttach with
              | .attached _ => "attached"
              | .refused reason => refusalText reason
            ownerIO pc (rec.put "stopAttach" stopAttachText)
  let bodyB : Runtime.PinnedConn → Runtime.Pinned Unit := fun pcB => do
    ownerIO pcB do
      pcBCell.atomically do set (some pcB)
      Event.signal pcBStored
      Event.wait startB
    let pcA? ← ownerIO pcB (pcACell.atomically do pure (← get))
    match pcA? with
    | some pcA =>
        let r ← Runtime.PinnedConn.attachWake pcA
        match r with
        | .refused reason => ownerIO pcB (rec.put "wrongOwnerRefusal" (refusalText reason))
        | .attached _ => ownerIO pcB (rec.put "wrongOwnerRefusal" "attached")
    | none => ownerIO pcB (rec.put "wrongOwnerRefusal" "missing")
    ownerIO pcB (Event.signal bDone)

  let serverA ← startRoute e0 1 "A" bodyA
  let serverB ← startRoute e1 1 "B" bodyB
  Event.wait pcAStored
  Event.wait pcBStored
  Event.wait step1Done
  -- Install a counting carrier wake after the route started carriers, then observe the
  -- stopped push later without disturbing the real wake path.
  Sched.Executor.setCarrierWake e0 (do
      wakeCount.atomically do modify (fun n => n + 1)
      Runtime.wakeOwnerLoops)
  Event.signal startB
  Event.wait bDone
  Event.wait qPreReady
  let some qPre ← qPreCell.atomically do pure (← get)
    | throw (IO.userError "LI1: qPre was not published")
  let preOffer ← Mpsc.tryOffer qPre (101 : Nat)
  Event.signal preOffered
  Event.wait qArmReady
  let some qArm ← qArmCell.atomically do pure (← get)
    | throw (IO.userError "LI1: qArm was not published")
  waitUntil (do return (← Mpsc.ownerArmed qArm))
  rec.put "armArmedObserved" "1"
  let producerTid ← tidNow
  let armOffer1 ← Mpsc.tryOffer qArm (201 : Nat)
  let armOffer2 ← Mpsc.tryOffer qArm (202 : Nat)
  Event.wait armDone
  Event.wait qRefReady
  let some qRef ← qRefCell.atomically do pure (← get)
    | throw (IO.userError "LI1: qRef was not published")
  waitUntil (do return (← Mpsc.ownerArmed qRef))
  rec.put "refArmedObserved" "1"
  let refusedBefore ← Mpsc.ownerWakeRefusedCount qRef
  let some reg2 ← reg2Cell.atomically do pure (← get)
    | throw (IO.userError "LI1: reg2 was not published")
  WakeRegistration.close reg2
  let refOffer ← Mpsc.tryOffer qRef (301 : Nat)
  let refusedCount ← Mpsc.ownerWakeRefusedCount qRef
  let resumedBeforeStop ← refResumedCell.atomically do pure (← get)
  Sched.Executor.stop e0
  Event.wait refBodyDone
  let outcomeA ← IO.wait serverA
  let outcomeB ← IO.wait serverB
  let wakeBeforeStopPush ← readCount wakeCount
  let stopPush ← do
    match reg2.target.ownerPush with
    | some push =>
        let before ← readCount itemCount
        let adm ← push (Task.Item.ofAction (countInc itemCount))
        let after ← readCount itemCount
        pure (admissionText adm, after - before)
    | none => pure ("noPush", 999)
  let wakeAfterStopPush ← readCount wakeCount
  let clReg2After ← reg2.isClosed
  let preTids ← metricTids e0
  let ownerTid? := listAt? preTids 0
  let ownerTidText := natText ownerTid?
  let groupText (o : Except IO.Error (Except IO.Error Unit)) : String :=
    match o with
    | .ok (.ok ()) => "ok"
    | _ => "error"
  rec.put "preOffer" (offerText preOffer)
  rec.put "armOffer1" (offerText armOffer1)
  rec.put "armOffer2" (offerText armOffer2)
  rec.put "refOffer" (offerText refOffer)
  rec.put "refusedBeforeClose" (toString refusedBefore.toNat)
  rec.put "refusedCount" (toString refusedCount.toNat)
  rec.put "refResumedBeforeStop" (toString resumedBeforeStop)
  rec.put "producerTid" (toString producerTid)
  rec.put "ownerTid" ownerTidText
  rec.put "reg2ClosedAfterClose" (boolText clReg2After)
  rec.put "stopPush" stopPush.1
  rec.put "stopPushItemDelta" (toString stopPush.2)
  rec.put "stopPushWakeDelta" (toString (wakeAfterStopPush - wakeBeforeStopPush))
  rec.put "groupA" (groupText outcomeA)
  rec.put "groupB" (groupText outcomeB)
  rec.put "scenario" "LI1"

private def runLI1 : IO UInt32 := do
  let rec ← Rec.new
  try
    li1Scenario rec
  catch err =>
    say s!"li|scenario=LI1|setupError={errorKind err}|errorText={errorText err}|done=1"
    return 2
  let keys := [
    "scenario", "ownAttach", "wrongOwnerRefusal", "duplicateAttach", "routeKind",
    "ownerWorker?", "matchE0W0", "matchE0W1", "matchE1W0", "isClosedBefore",
    "isClosedAfter", "postClosePush", "postCloseItemDelta", "fallbackItemDelta",
    "reattach", "reattachRoute", "reattachOwner", "reattachMatch", "reg2ClosedBefore",
    "staleAttach", "reg2Push", "preOwnerTid", "preResumedTid", "preArmedBefore",
    "preAwait", "drainedPre", "preSettleCount", "preInFlightAfter", "preDataAfter",
    "preWakeRefused", "preOffer", "armArmedObserved", "armPreTid", "armPostTid",
    "armAwait", "drainedArm", "armSettleCount", "armInFlightAfter", "armWakeRefused",
    "armArmedAfter", "armOffer1", "armOffer2", "producerTid", "ownerTid",
    "refArmedObserved", "refusedBeforeClose", "refOffer", "refusedCount",
    "refResumedBeforeStop", "refPreTid", "refPostTid", "refAwait",
    "reg2ClosedAfterClose", "stopAttach", "stopPush", "stopPushItemDelta",
    "stopPushWakeDelta", "groupA", "groupB", "done"]
  rec.put "done" "1"
  let line ← rowLine rec "li" keys
  say line
  return 0

-- =====================================================================================================
-- LI2 — shared-executor fixed worker wake adapter (scheduler-parked and native-poll modes)
-- =====================================================================================================

private partial def waitAllOwnerTids (c : Runtime.Carriers 256) : IO Unit := do
  let rows ← c.loopObservations
  if !rows.isEmpty && rows.all (fun r => r.ownerTid.isSome) then pure ()
  else waitAllOwnerTids c

private def ownerTidOf (c : Runtime.Carriers 256) (worker : Nat) : IO Nat := do
  waitAllOwnerTids c
  let row ← loopRow c worker
  match row.ownerTid with
  | some t => pure t
  | none   => throw (IO.userError s!"LI2: carrier {worker} has no owner thread id")

private def stageOwnerTask (e : Runtime.Executor 256) (task : Task.Async Unit) : IO Unit := do
  let cancel ← Task.Cancel.new
  let item := Task.Item.ofIndexed (some cancel)
    (fun i => Runtime.fired cancel e task (fun _ _ => pure ()) i)
  match ← e.tryPushPinnedRaw 0 item with
  | .accepted => pure ()
  | .refused  => throw (IO.userError "LI2 setup: pinned owner task on worker 0 was refused")

private def li2Mode (mode : String) (native : Bool) : IO String := do
  let rec ← Rec.new
  let eDecoy ← Runtime.Executor.newMetered 256 1
  let cD ← Runtime.startCarriers eDecoy 1
  let decoyTid ← ownerTidOf cD 0
  let decoyCell ← Std.Mutex.new (0 : Nat)
  let decoyDone ← Event.new
  let _ ← Runtime.Spawn.spawn eDecoy Runtime.Priority.normal (do
      let t ← aIO tidNow
      aIO (decoyCell.atomically do set t)
      aIO (Event.signal decoyDone))
  Event.wait decoyDone
  let decoyTaskTid ← decoyCell.atomically do pure (← get)
  let e ← Runtime.Executor.newMetered 256 (if native then 1 else 2)
  let hooks ← Runtime.Hooks.new
  let sigRegistered ← Event.new
  let sigTask? ←
    if native then
      let sigAsync : Task.Async Unit := do
        let rCancel ← aIO Task.Cancel.new
        let readiness : Task.Async Unit := do
          let t ← aIO tidNow
          aIO (rec.put "sigReadyTid" (toString t))
          aIO (Event.signal sigRegistered)
        let _ ← aIO (e.spawnInto 0 (Task.Item.ofIndexed (some rCancel)
          (fun i => Runtime.fired rCancel e readiness (fun _ _ => pure ()) i)))
        let _ ← Runtime.Leaf.awaitSignal hooks .sigterm false
        pure ()
      let h ← Runtime.Spawn.spawn e Runtime.Priority.normal sigAsync
      pure (some h)
    else pure (none : Option (Task.Task Unit))
  let c ← Runtime.startCarriers e (if native then 1 else 2)
  let ownerTid ← ownerTidOf c 0
  let worker1Tid ←
    if native then pure 0
    else ownerTidOf c 1
  let wakeCount ← Std.Mutex.new (0 : Nat)
  Sched.Executor.setCarrierWake e (do
      wakeCount.atomically do modify (fun n => n + 1)
      Runtime.wakeOwnerLoops)
  let token := Sched.Executor.ownerToken e
  let tokenD := Sched.Executor.ownerToken eDecoy
  let baselineSnap ← carrierSnapRow e 0

  -- Native-poll observed boundary: wait until two completed polls after the signal watch
  -- submission while parked=0 and parkCount=0.
  let (sigPollBefore, sigPollAfter, sigParked, sigParkCount) ←
    if native then
      Event.wait sigRegistered
      let rowBefore ← loopRow c 0
      let before := rowBefore.pollCount
      waitUntil do
        let row ← loopRow c 0
        let (_, parked) ← e.observe
        let snap ← carrierSnapRow e 0
        pure (row.pollCount >= before + 2 && parked == 0 && snap.parkCount == 0)
      let rowAfter ← loopRow c 0
      let (_, parked) ← e.observe
      let snap ← carrierSnapRow e 0
      rec.put "sigPollBefore" (toString before)
      rec.put "sigPollAfter" (toString rowAfter.pollCount)
      rec.put "sigParked" (toString parked)
      rec.put "sigParkCount" (toString snap.parkCount)
      pure (before, rowAfter.pollCount, parked, snap.parkCount)
    else
      rec.put "sigPollBefore" "0"
      rec.put "sigPollAfter" "0"
      rec.put "sigParked" "0"
      rec.put "sigParkCount" "0"
      rec.put "sigReadyTid" "0"
      pure (0, 0, 0, 0)

  -- Step 1: setup handle, validation, identity, duplicate, close/re-attach/stale slot.
  let w ← SharedWake.new e 0
  let handleWorker ← SharedWake.ownerWorker? w
  let invalidWorkerError ← do
    try
      let _ ← SharedWake.new e (Sched.Executor.workerCount e)
      pure "none"
    catch err => pure (errorKind err)
  let attach1 ← SharedWake.attach w
  let (reg1?, attachText) ← match attach1 with
    | .attached reg => pure (some reg, "attached")
    | .refused reason => pure (none, refusalText reason)
  let some reg1 := reg1? | throw (IO.userError s!"LI2 setup: attach refused {attachText}")
  let rk1 ← do let v ← reg1.routeKind; pure v
  let ow1 ← do let v ← reg1.ownerWorker?; pure v
  let m0 ← do let v ← reg1.matchesOwner token 0; pure v
  let m1 ← do let v ← reg1.matchesOwner token 1; pure v
  let md0 ← do let v ← reg1.matchesOwner tokenD 0; pure v
  let attachDup ← SharedWake.attach w
  let dupText := match attachDup with
    | .attached _ => "attached"
    | .refused reason => refusalText reason
  SharedWake.close w
  let reg1Closed ← do let v ← reg1.isClosed; pure v
  let attach2 ← SharedWake.attach w
  let (reg2?, attach2Text) ← match attach2 with
    | .attached reg => pure (some reg, "attached")
    | .refused reason => pure (none, refusalText reason)
  let some reg2 := reg2? | throw (IO.userError s!"LI2 setup: reattach refused {attach2Text}")
  let reg2ClosedBefore ← do let v ← reg2.isClosed; pure v
  WakeRegistration.close reg1
  let staleAttach ← SharedWake.attach w
  let staleText := match staleAttach with
    | .attached _ => "attached"
    | .refused reason => refusalText reason
  rec.put "scenario" "LI2"
  rec.put "mode" mode
  rec.put "handleWorker" (toString handleWorker)
  rec.put "invalidWorkerError" invalidWorkerError
  rec.put "ownAttach" attachText
  rec.put "routeKind" (wakeRouteText rk1)
  rec.put "ownerWorker?" (optionNatText ow1)
  rec.put "matchE0W0" (boolText m0)
  rec.put "matchE0W1" (boolText m1)
  rec.put "matchEDecoyW0" (boolText md0)
  rec.put "duplicateAttach" dupText
  rec.put "reg1Closed" (boolText reg1Closed)
  rec.put "reg2Closed" (boolText reg2ClosedBefore)
  rec.put "staleAttach" staleText
  rec.put "reattach" attach2Text
  rec.put "ownerTid" (toString ownerTid)
  rec.put "worker1Tid" (if native then "none" else toString worker1Tid)
  rec.put "decoyTid" (toString decoyTid)
  rec.put "decoyTaskTid" (toString decoyTaskTid)

  -- Step 2: publish-before-arm.
  let qPre ← Mpsc.new 4 4
  Mpsc.attachOwner qPre reg2.target
  let preOffer ← Mpsc.tryOffer qPre (101 : Nat)
  let preArmedBefore ← Mpsc.ownerArmed qPre
  let preDone ← Event.new
  let preOwnerAsync : Task.Async Unit := do
    let preTid ← aIO tidNow
    let ready ← Mpsc.awaitOwner qPre
    let resumedTid ← aIO tidNow
    let drained ← aIO (takeNatBatch qPre 8)
    let _ ← aIO (do let v ← Mpsc.settleInFlight qPre drained.length; pure v)
    let inflight ← aBase (Mpsc.inFlight qPre)
    let dc ← aBase (Mpsc.dataCount qPre)
    let refused ← aBase (Mpsc.ownerWakeRefusedCount qPre)
    aIO (rec.put "prePreTid" (toString preTid))
    aIO (rec.put "prePostTid" (toString resumedTid))
    aIO (rec.put "preAwait" (ownerReadyText ready))
    aIO (rec.put "drainedPre" (seqText drained))
    aIO (rec.put "preSettleCount" (toString drained.length))
    aIO (rec.put "preInFlightAfter" (toString inflight.toNat))
    aIO (rec.put "preDataAfter" (toString dc.toNat))
    aIO (rec.put "preWakeRefused" (toString refused.toNat))
    aIO (Event.signal preDone)
  stageOwnerTask e preOwnerAsync
  Event.wait preDone
  rec.put "preOffer" (offerText preOffer)
  rec.put "preArmedBefore" (if preArmedBefore then "1" else "0")

  -- Step 3: arm-before-wait and observed scheduler/native boundary.
  let qArm ← Mpsc.new 8 4
  Mpsc.attachOwner qArm reg2.target
  let armDone ← Event.new
  let armBaseline ← carrierSnapRow e 0
  let armOwnerAsync : Task.Async Unit := do
    let preTid ← aIO tidNow
    let ready ← Mpsc.awaitOwner qArm
    let postTid ← aIO tidNow
    let drained ← aIO (takeNatBatch qArm 8)
    let _ ← aIO (do let v ← Mpsc.settleInFlight qArm drained.length; pure v)
    let inflight ← aBase (Mpsc.inFlight qArm)
    let dc ← aBase (Mpsc.dataCount qArm)
    let refused ← aBase (Mpsc.ownerWakeRefusedCount qArm)
    let armedAfter ← aBase (Mpsc.ownerArmed qArm)
    aIO (rec.put "armPreTid" (toString preTid))
    aIO (rec.put "armPostTid" (toString postTid))
    aIO (rec.put "armAwait" (ownerReadyText ready))
    aIO (rec.put "drainedArm" (seqText drained))
    aIO (rec.put "armSettleCount" (toString drained.length))
    aIO (rec.put "armInFlightAfter" (toString inflight.toNat))
    aIO (rec.put "armDataAfter" (toString dc.toNat))
    aIO (rec.put "armWakeRefused" (toString refused.toNat))
    aIO (rec.put "armArmedAfter" (if armedAfter then "1" else "0"))
    aIO (Event.signal armDone)
  stageOwnerTask e armOwnerAsync
  waitUntil do
    let armed ← Mpsc.ownerArmed qArm
    if !armed then pure false
    else if native then pure true
    else
      let snap ← carrierSnapRow e 0
      let (_, parked) ← e.observe
      pure (snap.parkCount > armBaseline.parkCount && parked >= 1)
  let preWakeSnap ← carrierSnapRow e 0
  let preWakeLoop ← loopRow c 0
  let (_, parkedBefore) ← e.observe
  let wakeBefore ← readCount wakeCount
  let producerTid ← tidNow
  let armOffer1 ← Mpsc.tryOffer qArm (201 : Nat)
  let armOffer2 ← Mpsc.tryOffer qArm (202 : Nat)
  Event.wait armDone
  let (parkCountAfter, unparkCountAfter, parkedAfter, pollCountAfter) ←
    if native then
      waitUntil do
        let row ← loopRow c 0
        let (_, parked) ← e.observe
        let snap ← carrierSnapRow e 0
        pure (row.pollCount > preWakeLoop.pollCount && parked == 0 && snap.parkCount == 0)
      let rowAfter ← loopRow c 0
      let (_, parked) ← e.observe
      let snap ← carrierSnapRow e 0
      pure (snap.parkCount, snap.unparkCount, parked, rowAfter.pollCount)
    else
      waitUntil do
        let snap ← carrierSnapRow e 0
        pure (snap.unparkCount > preWakeSnap.unparkCount && snap.parkCount > preWakeSnap.parkCount)
      let rowAfter ← loopRow c 0
      let (_, parked) ← e.observe
      let snap ← carrierSnapRow e 0
      pure (snap.parkCount, snap.unparkCount, parked, rowAfter.pollCount)
  let wakeAfter ← readCount wakeCount
  rec.put "armArmedObserved" "1"
  rec.put "armOffer1" (offerText armOffer1)
  rec.put "armOffer2" (offerText armOffer2)
  rec.put "producerTid" (toString producerTid)
  rec.put "parkedBefore" (toString parkedBefore)
  rec.put "parkedAfter" (toString parkedAfter)
  rec.put "parkCountBefore" (toString preWakeSnap.parkCount)
  rec.put "parkCountAfter" (toString parkCountAfter)
  rec.put "unparkCountBefore" (toString preWakeSnap.unparkCount)
  rec.put "unparkCountAfter" (toString unparkCountAfter)
  rec.put "parkDelta" (toString (parkCountAfter - preWakeSnap.parkCount))
  rec.put "unparkDelta" (toString (unparkCountAfter - preWakeSnap.unparkCount))
  rec.put "pollCountBefore" (toString preWakeLoop.pollCount)
  rec.put "pollCountAfter" (toString pollCountAfter)
  rec.put "pollDelta" (toString (pollCountAfter - preWakeLoop.pollCount))
  rec.put "wakeCallsBefore" (toString wakeBefore)
  rec.put "wakeCallsAfter" (toString wakeAfter)
  rec.put "wakeCallsDelta" (toString (wakeAfter - wakeBefore))

  -- Step 4: close/refusal, reattach, accepted pre-stop push served, then stop/refusal.
  let itemCount ← Std.Mutex.new (0 : Nat)
  WakeRegistration.close reg2
  let closeWakeBefore ← readCount wakeCount
  let (closePush, closeItemDelta) ← do
    match reg2.target.ownerPush with
    | some push =>
        let before ← readCount itemCount
        let adm ← push (Task.Item.ofAction (countInc itemCount))
        let after ← readCount itemCount
        pure (admissionText adm, after - before)
    | none => pure ("noPush", 999)
  let closeWakeAfter ← readCount wakeCount
  let fallbackDelta ← do
    let before ← readCount itemCount
    reg2.target.fallback (Task.Item.ofAction (countInc itemCount))
    let after ← readCount itemCount
    pure (after - before)
  let attach3 ← SharedWake.attach w
  let (reg3?, attach3Text) ← match attach3 with
    | .attached reg => pure (some reg, "attached")
    | .refused reason => pure (none, refusalText reason)
  let some reg3 := reg3? | throw (IO.userError s!"LI2 setup: reattach 3 refused {attach3Text}")
  let rk3 ← do let v ← reg3.routeKind; pure v
  let ow3 ← do let v ← reg3.ownerWorker?; pure v
  let m30 ← do let v ← reg3.matchesOwner token 0; pure v
  WakeRegistration.close reg2
  let stale2 ← SharedWake.attach w
  let stale2Text := match stale2 with
    | .attached _ => "attached"
    | .refused reason => refusalText reason
  -- accepted push before stop is accepted-and-served on the owner worker
  let qDrain ← Mpsc.new 4 4
  Mpsc.attachOwner qDrain reg3.target
  let drainDone ← Event.new
  let drainOwnerAsync : Task.Async Unit := do
    let ready ← Mpsc.awaitOwner qDrain
    let postTid ← aIO tidNow
    let drained ← aIO (takeNatBatch qDrain 8)
    let _ ← aIO (do let v ← Mpsc.settleInFlight qDrain drained.length; pure v)
    let inflight ← aBase (Mpsc.inFlight qDrain)
    aIO (rec.put "drainAwait" (ownerReadyText ready))
    aIO (rec.put "drainPostTid" (toString postTid))
    aIO (rec.put "drainDrained" (seqText drained))
    aIO (rec.put "drainInFlightAfter" (toString inflight.toNat))
    aIO (Event.signal drainDone)
  stageOwnerTask e drainOwnerAsync
  waitUntil do return (← Mpsc.ownerArmed qDrain)
  let drainOffer ← Mpsc.tryOffer qDrain (501 : Nat)
  Event.wait drainDone
  Sched.Executor.stop e
  let stopAttach ← SharedWake.attach w
  let stopAttachText := match stopAttach with
    | .attached _ => "attached"
    | .refused reason => refusalText reason
  let wakeBeforeStopPush ← readCount wakeCount
  let (stopPush, stopPushItemDelta) ← do
    match reg3.target.ownerPush with
    | some push =>
        let before ← readCount itemCount
        let adm ← push (Task.Item.ofAction (countInc itemCount))
        let after ← readCount itemCount
        pure (admissionText adm, after - before)
    | none => pure ("noPush", 999)
  let wakeAfterStopPush ← readCount wakeCount
  let reg3Closed ← do let v ← reg3.isClosed; pure v
  rec.put "closePush" closePush
  rec.put "closePushItemDelta" (toString closeItemDelta)
  rec.put "closePushWakeDelta" (toString (closeWakeAfter - closeWakeBefore))
  rec.put "fallbackItemDelta" (toString fallbackDelta)
  rec.put "reattach" attach3Text
  rec.put "reattachRoute" (wakeRouteText rk3)
  rec.put "reattachOwner" (optionNatText ow3)
  rec.put "reattachMatch" (boolText m30)
  rec.put "reattachStale" stale2Text
  rec.put "drainOffer" (offerText drainOffer)
  rec.put "stopAttach" stopAttachText
  rec.put "stopPush" stopPush
  rec.put "stopPushItemDelta" (toString stopPushItemDelta)
  rec.put "stopPushWakeDelta" (toString (wakeAfterStopPush - wakeBeforeStopPush))
  rec.put "stopPushRegClosed" (boolText reg3Closed)
  c.stop
  c.join
  cD.stop
  cD.join
  match sigTask? with
  | some h =>
      try
        Task.Task.cancel h (Runtime.sharedPush e) ()
      catch _ => pure ()
  | none => pure ()
  rec.put "done" "1"
  let keys := [
    "scenario", "mode", "handleWorker", "invalidWorkerError", "ownAttach", "routeKind",
    "ownerWorker?", "matchE0W0", "matchE0W1", "matchEDecoyW0", "duplicateAttach",
    "reg1Closed", "reg2Closed", "staleAttach", "reattach", "ownerTid", "worker1Tid",
    "decoyTid", "decoyTaskTid", "sigPollBefore", "sigPollAfter", "sigParked",
    "sigParkCount", "sigReadyTid", "preOffer", "preArmedBefore", "prePreTid",
    "prePostTid", "preAwait", "drainedPre", "preSettleCount", "preInFlightAfter",
    "preDataAfter", "preWakeRefused", "armArmedObserved", "armOffer1", "armOffer2",
    "producerTid", "armPreTid", "armPostTid", "armAwait", "drainedArm",
    "armSettleCount", "armInFlightAfter", "armDataAfter", "armWakeRefused",
    "armArmedAfter", "parkedBefore", "parkedAfter", "parkCountBefore",
    "parkCountAfter", "unparkCountBefore", "unparkCountAfter", "parkDelta",
    "unparkDelta", "pollCountBefore", "pollCountAfter", "pollDelta",
    "wakeCallsBefore", "wakeCallsAfter", "wakeCallsDelta", "closePush",
    "closePushItemDelta", "closePushWakeDelta", "fallbackItemDelta",
    "reattachRoute", "reattachOwner", "reattachMatch", "reattachStale",
    "drainOffer", "drainAwait", "drainPostTid", "drainDrained",
    "drainInFlightAfter", "stopAttach", "stopPush", "stopPushItemDelta",
    "stopPushWakeDelta", "stopPushRegClosed", "done"]
  rowLine rec "li" keys

private def runLI2 : IO UInt32 := do
  let line1 ← li2Mode "scheduler" false
  say line1
  let line2 ← li2Mode "native" true
  say line2
  return 0


-- =====================================================================================================
-- LI3 — external OS-thread worker: MPSC owner wake, explicit SPSC deliverWake, shutdown/refusal
-- =====================================================================================================

private partial def awaitTaskValue {α : Type} (t : Task.Task α) : IO α := do
  match ← t.cell.value? with
  | some v => pure v
  | none   => awaitTaskValue t

private def attachResultText : WakeAttachResult → String
  | .attached _ => "attached"
  | .refused reason => refusalText reason

private def li3Scenario (rec : Rec) : IO Unit := do
  let mainTid ← tidNow
  let eDecoy ← Runtime.Executor.newMetered 256 1
  let tokenD := Sched.Executor.ownerToken eDecoy
  let ew ← ExternalWorker.new
  let p1 ← ExternalWorker.spawn ew (aIO do
      let t ← tidNow
      rec.put "probeTid" (toString t)
      pure t)
  let extTidFromTask ← awaitTaskValue p1
  rec.put "probeTid" (toString extTidFromTask)
  let p2 ← ExternalWorker.spawn ew (aIO do
      let t ← tidNow
      rec.put "probe2Tid" (toString t)
      pure t)
  let extTid2 ← awaitTaskValue p2
  rec.put "probe2Tid" (toString extTid2)

  let attach1 ← ew.attachWake
  let reg1? ← match attach1 with
    | .attached r => pure (some r)
    | .refused _ => pure (none : Option WakeRegistration)
  let some reg1 := reg1? | throw (IO.userError "LI3: could not attach first registration")
  let rk1 ← do let v ← reg1.routeKind; pure v
  let ow1 ← do let v ← reg1.ownerWorker?; pure v
  let md0 ← do let v ← reg1.matchesOwner tokenD 0; pure v
  let md1 ← do let v ← reg1.matchesOwner tokenD 1; pure v
  let duplicate ← ew.attachWake
  let duplicateText := attachResultText duplicate
  WakeRegistration.close reg1
  let reg1Closed ← do let v ← reg1.isClosed; pure v
  let attach2 ← ew.attachWake
  let rMain? ← match attach2 with
    | .attached r => pure (some r)
    | .refused _ => pure (none : Option WakeRegistration)
  let some rMain := rMain? | throw (IO.userError "LI3: could not reattach registration")
  WakeRegistration.close reg1
  let staleAttach ← ew.attachWake
  let staleAttachText := attachResultText staleAttach
  let rMainClosed ← do let v ← rMain.isClosed; pure v
  let itemCount ← Std.Mutex.new (0 : Nat)
  let fallbackDelta ← do
    let before ← readCount itemCount
    rMain.target.fallback (Task.Item.ofAction (countInc itemCount))
    let after ← readCount itemCount
    pure (after - before)
  rec.put "scenario" "LI3"
  rec.put "mainTid" (toString mainTid)
  rec.put "extTid" (toString extTidFromTask)
  rec.put "extTid2" (toString extTid2)
  rec.put "routeKind" (wakeRouteText rk1)
  rec.put "ownerWorker?" (optionNatText ow1)
  rec.put "matchDecoyW0" (boolText md0)
  rec.put "matchDecoyW1" (boolText md1)
  rec.put "duplicateAttach" duplicateText
  rec.put "reg1Closed" (boolText reg1Closed)
  rec.put "staleAttach" staleAttachText
  rec.put "regMainClosed" (boolText rMainClosed)
  rec.put "fallbackItemDelta" (toString fallbackDelta)

  -- Step 2: MPSC publish-before-arm.
  let qPre ← Mpsc.new 4 4
  Mpsc.attachOwner qPre rMain.target
  let preOffer ← Mpsc.tryOffer qPre (101 : Nat)
  let preArmedBefore ← Mpsc.ownerArmed qPre
  let preDone ← Event.new
  let _preTask ← ExternalWorker.spawn ew (do
      let preTid ← aIO tidNow
      let ready ← Mpsc.awaitOwner qPre
      let postTid ← aIO tidNow
      let drained ← aIO (takeNatBatch qPre 8)
      let _ ← aIO (do let v ← Mpsc.settleInFlight qPre drained.length; pure v)
      let inflight ← aBase (Mpsc.inFlight qPre)
      let dc ← aBase (Mpsc.dataCount qPre)
      let refused ← aBase (Mpsc.ownerWakeRefusedCount qPre)
      aIO (rec.put "prePreTid" (toString preTid))
      aIO (rec.put "prePostTid" (toString postTid))
      aIO (rec.put "preAwait" (ownerReadyText ready))
      aIO (rec.put "drainedPre" (seqText drained))
      aIO (rec.put "preSettleCount" (toString drained.length))
      aIO (rec.put "preInFlightAfter" (toString inflight.toNat))
      aIO (rec.put "preDataAfter" (toString dc.toNat))
      aIO (rec.put "preWakeRefused" (toString refused.toNat))
      aIO (Event.signal preDone))
  Event.wait preDone
  rec.put "preOffer" (offerText preOffer)
  rec.put "preArmedBefore" (if preArmedBefore then "1" else "0")

  -- Step 3: MPSC arm-before-wait with a distinct producer thread.
  let qArm ← Mpsc.new 8 4
  Mpsc.attachOwner qArm rMain.target
  let armDone ← Event.new
  let _armTask ← ExternalWorker.spawn ew (do
      let preTid ← aIO tidNow
      let ready ← Mpsc.awaitOwner qArm
      let postTid ← aIO tidNow
      let drained ← aIO (takeNatBatch qArm 8)
      let _ ← aIO (do let v ← Mpsc.settleInFlight qArm drained.length; pure v)
      let inflight ← aBase (Mpsc.inFlight qArm)
      let dc ← aBase (Mpsc.dataCount qArm)
      let refused ← aBase (Mpsc.ownerWakeRefusedCount qArm)
      let armedAfter ← aBase (Mpsc.ownerArmed qArm)
      aIO (rec.put "armPreTid" (toString preTid))
      aIO (rec.put "armPostTid" (toString postTid))
      aIO (rec.put "armAwait" (ownerReadyText ready))
      aIO (rec.put "drainedArm" (seqText drained))
      aIO (rec.put "armSettleCount" (toString drained.length))
      aIO (rec.put "armInFlightAfter" (toString inflight.toNat))
      aIO (rec.put "armDataAfter" (toString dc.toNat))
      aIO (rec.put "armWakeRefused" (toString refused.toNat))
      aIO (rec.put "armOwnerArmedAfter" (if armedAfter then "1" else "0"))
      aIO (Event.signal armDone))
  waitUntil do return (← Mpsc.ownerArmed qArm)
  rec.put "armArmedBefore" "1"
  let prodReady ← Event.new
  let prodGo ← Event.new
  let prodDone ← Event.new
  let prodTidCell ← Std.Mutex.new (0 : Nat)
  let prodResCell ← Std.Mutex.new ("" : String)
  let _prodTask ← IO.asTask (do
      let t ← tidNow
      prodTidCell.atomically do set t
      Event.signal prodReady
      Event.wait prodGo
      let o1 ← Mpsc.tryOffer qArm (201 : Nat)
      let o2 ← Mpsc.tryOffer qArm (202 : Nat)
      let o3 ← Mpsc.tryOffer qArm (203 : Nat)
      let o4 ← Mpsc.tryOffer qArm (204 : Nat)
      prodResCell.atomically do
        set (offerText o1 ++ "," ++ offerText o2 ++ "," ++ offerText o3 ++ "," ++ offerText o4)
      Event.signal prodDone) _root_.Task.Priority.dedicated
  Event.wait prodReady
  let armProducerTid ← prodTidCell.atomically do pure (← get)
  Event.signal prodGo
  Event.wait prodDone
  Event.wait armDone
  let armOffers ← prodResCell.atomically do pure (← get)
  rec.put "armOffers" armOffers
  rec.put "armProducerTid" (toString armProducerTid)

  -- Step 4: SPSC explicit deliverWake pump, then closed-target refusal.
  let ring ← SpscRing.new 8
  let pa ← SpscRing.attachProducer ring 11
  let prod1? ← match pa with
    | .attached p => pure (some p)
    | _ => pure (none : Option SpscProducer)
  let some prod1 := prod1? | throw (IO.userError "LI3: SPSC producer not attached")
  let ca ← SpscRing.attachConsumer ring 22
  let cons1? ← match ca with
    | .attached c => pure (some c)
    | _ => pure (none : Option SpscConsumer)
  let some cons1 := cons1? | throw (IO.userError "LI3: SPSC consumer not attached")
  let arm11 ← SpscConsumer.arm cons1 22
  let spscArm1 := spscArmText arm11
  let spscProdReady ← Event.new
  let spscProdDone ← Event.new
  let spscProdTidCell ← Std.Mutex.new (0 : Nat)
  let spscProdResCell ← Std.Mutex.new ("" : String)
  let _spscProd ← IO.asTask (do
      let t ← tidNow
      spscProdTidCell.atomically do set t
      Event.signal spscProdReady
      let o ← SpscProducer.tryOffer prod1 11 (301 : Nat)
      spscProdResCell.atomically do set (spscOfferText o)
      Event.signal spscProdDone) _root_.Task.Priority.dedicated
  Event.wait spscProdReady
  let spscProdTid ← spscProdTidCell.atomically do pure (← get)
  Event.wait spscProdDone
  let spscOffer1 ← spscProdResCell.atomically do pure (← get)
  let pumpDone ← Event.new
  let pumpTidCell ← Std.Mutex.new (0 : Nat)
  let pumpTakenCell ← Std.Mutex.new (none : Option Nat)
  let pumpQueuedCell ← Std.Mutex.new (0 : Nat)
  let pumpItem : Task.Item := Task.Item.ofAction do
    let t ← tidNow
    pumpTidCell.atomically do set t
    let r ← SpscConsumer.tryTake (α := Nat) cons1 22
    match r with
    | .item v => pumpTakenCell.atomically do set (some v)
    | _ => pure ()
    let qc ← SpscRing.queuedCount ring
    pumpQueuedCell.atomically do set qc.toNat
    Event.signal pumpDone
  let delivererTid ← tidNow
  let disp1 ← SpscConsumer.deliverWake cons1 22 rMain.target pumpItem
  Event.wait pumpDone
  let pumpTid ← pumpTidCell.atomically do pure (← get)
  let pumpTaken ← pumpTakenCell.atomically do pure (← get)
  let pumpQueued ← pumpQueuedCell.atomically do pure (← get)
  rec.put "spscArm1" spscArm1
  rec.put "spscOffer1" spscOffer1
  rec.put "spscDeliver1" (spscDispatchText disp1)
  rec.put "spscProducerTid" (toString spscProdTid)
  rec.put "spscDelivererTid" (toString delivererTid)
  rec.put "spscPumpTid" (toString pumpTid)
  rec.put "spscPumpTaken" (natText pumpTaken)
  rec.put "spscQueuedAfter" (toString pumpQueued)

  WakeRegistration.close rMain
  let rMainClosedAfter ← do let v ← rMain.isClosed; pure v
  let ring2 ← SpscRing.new 8
  let pa2 ← SpscRing.attachProducer ring2 33
  let prod2? ← match pa2 with
    | .attached p => pure (some p)
    | _ => pure (none : Option SpscProducer)
  let some prod2 := prod2? | throw (IO.userError "LI3: SPSC2 producer not attached")
  let ca2 ← SpscRing.attachConsumer ring2 44
  let cons2? ← match ca2 with
    | .attached c => pure (some c)
    | _ => pure (none : Option SpscConsumer)
  let some cons2 := cons2? | throw (IO.userError "LI3: SPSC2 consumer not attached")
  let arm12 ← SpscConsumer.arm cons2 44
  let spscArm2 := spscArmText arm12
  let spsc2ProdReady ← Event.new
  let spsc2ProdDone ← Event.new
  let spsc2ProdResCell ← Std.Mutex.new ("" : String)
  let _spscProd2 ← IO.asTask (do
      Event.signal spsc2ProdReady
      let o ← SpscProducer.tryOffer prod2 33 (302 : Nat)
      spsc2ProdResCell.atomically do set (spscOfferText o)
      Event.signal spsc2ProdDone) _root_.Task.Priority.dedicated
  Event.wait spsc2ProdReady
  Event.wait spsc2ProdDone
  let spscOffer2 ← spsc2ProdResCell.atomically do pure (← get)
  let pump2Count ← Std.Mutex.new (0 : Nat)
  let pump2Item : Task.Item := Task.Item.ofAction (countInc pump2Count)
  let disp2 ← SpscConsumer.deliverWake cons2 44 rMain.target pump2Item
  rec.put "spscArm2" spscArm2
  rec.put "spscOffer2" spscOffer2
  rec.put "spscDeliver2" (spscDispatchText disp2)
  rec.put "regMainClosedAfter" (boolText rMainClosedAfter)

  -- Step 5: close/detach refusal and shutdown.
  let attachRef ← ew.attachWake
  let rRef? ← match attachRef with
    | .attached r => pure (some r)
    | _ => pure (none : Option WakeRegistration)
  let some rRef := rRef? | throw (IO.userError "LI3: could not attach refusal registration")
  let qRef ← Mpsc.new 4 4
  Mpsc.attachOwner qRef rRef.target
  let refResumedCell ← Std.Mutex.new (0 : Nat)
  let refTask ← ExternalWorker.spawn ew (do
      let preTid ← aIO tidNow
      let ready ← Mpsc.awaitOwner qRef
      aIO (refResumedCell.atomically do set 1)
      aIO (rec.put "refAwaitIf" (ownerReadyText ready))
      aIO (rec.put "refPostTidIf" (toString preTid))
      pure ())
  waitUntil do return (← Mpsc.ownerArmed qRef)
  rec.put "refArmedBefore" "1"
  let refusedBefore ← Mpsc.ownerWakeRefusedCount qRef
  WakeRegistration.close rRef
  let refOffer ← Mpsc.tryOffer qRef (401 : Nat)
  let refusedCount ← Mpsc.ownerWakeRefusedCount qRef
  let refResumed ← refResumedCell.atomically do pure (← get)
  let refPending ← do
    match ← refTask.cell.value? with
    | some _ => pure 0
    | none => pure 1
  ew.shutdownAndWait
  let refPostStopSpawn ← do
    try
      let _ ← ExternalWorker.spawn ew (aIO (pure ()))
      pure "none"
    catch err => pure (errorKind err)
  let refPostStopAttach ← ew.attachWake
  rec.put "refOffer" (offerText refOffer)
  rec.put "refWakeRefusedBefore" (toString refusedBefore.toNat)
  rec.put "refWakeRefusedCount" (toString refusedCount.toNat)
  rec.put "refOwnerResumed" (toString refResumed)
  rec.put "refOwnerPending" (toString refPending)
  rec.put "refPostStopSpawn" refPostStopSpawn
  rec.put "refPostStopAttach" (attachResultText refPostStopAttach)

  -- Graceful drain worker: queued A then B; B resolves A's join on the closing route.
  let ewDrain ← ExternalWorker.new
  let attachDrain ← ewDrain.attachWake
  let rDrain? ← match attachDrain with
    | .attached r => pure (some r)
    | _ => pure (none : Option WakeRegistration)
  let some rDrain := rDrain? | throw (IO.userError "LI3: could not attach drain registration")
  let phaseOpen ← ewDrain.attachWake
  rec.put "drainPhaseOpen" (attachResultText phaseOpen)
  let holdEntered ← Event.new
  let releaseHold ← Event.new
  let extDrainCell ← Std.Mutex.new (0 : Nat)
  let _holdTask ← ExternalWorker.spawn ewDrain (aIO do
      let t ← tidNow
      extDrainCell.atomically do set t
      Event.signal holdEntered
      Event.wait releaseHold)
  Event.wait holdEntered
  let joinA ← Task.Join.new
  let cancelA ← Task.Cancel.new
  let handleA : Task.Task Unit := ⟨joinA, cancelA⟩
  let aEntryCell ← Std.Mutex.new (0 : Nat)
  let aResumeCell ← Std.Mutex.new (0 : Nat)
  let bTidCell ← Std.Mutex.new (0 : Nat)
  let aDoneCell ← Std.Mutex.new (0 : Nat)
  let bDoneCell ← Std.Mutex.new (0 : Nat)
  let _taskA ← ExternalWorker.spawn ewDrain (do
      let t ← aIO tidNow
      aIO (aEntryCell.atomically do set t)
      let _ ← Task.Async.await handleA
      let t2 ← aIO tidNow
      aIO (aResumeCell.atomically do set t2)
      aIO (aDoneCell.atomically do set 1)
      pure ())
  let _taskB ← ExternalWorker.spawn ewDrain (do
      let t ← aIO tidNow
      aIO (bTidCell.atomically do set t)
      let push ← Task.Async.push
      let _ ← aIO (Task.Join.resolveFirst joinA push ())
      aIO (bDoneCell.atomically do set 1)
      pure ())
  let shutdownTask ← IO.asTask (ewDrain.shutdownAndWait) _root_.Task.Priority.dedicated
  waitUntil do
    let a ← ewDrain.attachWake
    match a with
    | .refused .stopped => pure true
    | .refused .alreadyAttached => pure false
    | _ => pure false
  let phaseClosing ← ewDrain.attachWake
  rec.put "drainPhaseClosing" (attachResultText phaseClosing)
  Event.signal releaseHold
  match ← IO.wait shutdownTask with
  | .ok () => pure ()
  | .error err => throw err
  let aEntry ← aEntryCell.atomically do pure (← get)
  let aResume ← aResumeCell.atomically do pure (← get)
  let bTid ← bTidCell.atomically do pure (← get)
  let aDone ← aDoneCell.atomically do pure (← get)
  let bDone ← bDoneCell.atomically do pure (← get)
  let extDrainTid ← extDrainCell.atomically do pure (← get)
  ewDrain.shutdownAndWait
  let drainPostStopSpawn ← do
    try
      let _ ← ExternalWorker.spawn ewDrain (aIO (pure ()))
      pure "none"
    catch err => pure (errorKind err)
  let drainPostStopAttach ← ewDrain.attachWake
  let drainStalePushItemCount ← Std.Mutex.new (0 : Nat)
  let drainStalePush ← do
    match rDrain.target.ownerPush with
    | some push =>
        let before ← readCount drainStalePushItemCount
        let adm ← push (Task.Item.ofAction (countInc drainStalePushItemCount))
        let after ← readCount drainStalePushItemCount
        pure (admissionText adm, after - before)
    | none => pure ("noPush", 999)
  let rDrainClosed ← do let v ← rDrain.isClosed; pure v
  rec.put "drainExtTid" (toString extDrainTid)
  rec.put "drainAEntryTid" (toString aEntry)
  rec.put "drainAResumeTid" (toString aResume)
  rec.put "drainBTid" (toString bTid)
  rec.put "drainADone" (toString aDone)
  rec.put "drainBDone" (toString bDone)
  rec.put "drainPostStopSpawn" drainPostStopSpawn
  rec.put "drainPostStopAttach" (attachResultText drainPostStopAttach)
  rec.put "drainStalePush" drainStalePush.1
  rec.put "drainStalePushItemDelta" (toString drainStalePush.2)
  rec.put "drainStaleRegClosed" (boolText rDrainClosed)

  -- Cancellation subcase on a separate external worker.
  let ewCancel ← ExternalWorker.new
  let cProbe ← ExternalWorker.spawn ewCancel (aIO do let t ← tidNow; pure t)
  let extCancelTid ← awaitTaskValue cProbe
  let attachCancel ← ewCancel.attachWake
  let rCancel? ← match attachCancel with
    | .attached r => pure (some r)
    | _ => pure (none : Option WakeRegistration)
  let some rCancel := rCancel? | throw (IO.userError "LI3: could not attach cancel registration")
  let qCancel ← Mpsc.new 4 4
  Mpsc.attachOwner qCancel rCancel.target
  let cPreCell ← Std.Mutex.new (0 : Nat)
  let cResumedCell ← Std.Mutex.new (0 : Nat)
  let cTask ← ExternalWorker.spawn ewCancel (do
      let t ← aIO tidNow
      aIO (cPreCell.atomically do set t)
      let _ ← Mpsc.awaitOwner qCancel
      aIO (cResumedCell.atomically do set 1)
      pure "owner-resumed")
  waitUntil do return (← Mpsc.ownerArmed qCancel)
  rec.put "cancelArmedBefore" "1"
  let dPreCell ← Std.Mutex.new (0 : Nat)
  let dPostCell ← Std.Mutex.new (0 : Nat)
  let dValCell ← Std.Mutex.new ("" : String)
  let dDone ← Event.new
  let _dTask ← ExternalWorker.spawn ewCancel (do
      let t ← aIO tidNow
      aIO (dPreCell.atomically do set t)
      let v ← Task.Async.await cTask
      let t2 ← aIO tidNow
      aIO (dPostCell.atomically do set t2)
      aIO (dValCell.atomically do set v)
      aIO (Event.signal dDone)
      pure ())
  waitUntil do
    let n ← Task.Join.waiterCount cTask.cell
    pure (n > 0)
  let eTidCell ← Std.Mutex.new (0 : Nat)
  let _eTask ← ExternalWorker.spawn ewCancel (do
      let t ← aIO tidNow
      aIO (eTidCell.atomically do set t)
      let push ← Task.Async.push
      aIO (Task.Task.cancel cTask push "cancelled-on-ext")
      pure ())
  Event.wait dDone
  let dPre ← dPreCell.atomically do pure (← get)
  let dPost ← dPostCell.atomically do pure (← get)
  let dVal ← dValCell.atomically do pure (← get)
  let eTid ← eTidCell.atomically do pure (← get)
  let cPre ← cPreCell.atomically do pure (← get)
  let cResumed ← cResumedCell.atomically do pure (← get)
  let cancelOffer ← Mpsc.tryOffer qCancel (601 : Nat)
  let cancelArmedAfter ← Mpsc.ownerArmed qCancel
  let cancelRefused ← Mpsc.ownerWakeRefusedCount qCancel
  ewCancel.shutdownAndWait
  rec.put "cancelWorkerTid" (toString extCancelTid)
  rec.put "cancelPreTid" (toString cPre)
  rec.put "cancelCancellerTid" (toString eTid)
  rec.put "cancelObserverPreTid" (toString dPre)
  rec.put "cancelObserverTid" (toString dPost)
  rec.put "cancelValue" dVal
  rec.put "cancelOwnerResumed" (toString cResumed)
  rec.put "cancelOffer" (offerText cancelOffer)
  rec.put "cancelArmedAfter" (if cancelArmedAfter then "1" else "0")
  rec.put "cancelWakeRefused" (toString cancelRefused.toNat)
  let pump2CountNow ← readCount pump2Count
  rec.put "spscPump2ItemDelta" (toString pump2CountNow)
  rec.put "done" "1"

private def runLI3 : IO UInt32 := do
  let rec ← Rec.new
  li3Scenario rec
  let keys := [
    "scenario", "mainTid", "probeTid", "probe2Tid", "extTid", "extTid2",
    "routeKind", "ownerWorker?", "matchDecoyW0", "matchDecoyW1",
    "duplicateAttach", "reg1Closed", "staleAttach", "regMainClosed",
    "fallbackItemDelta", "preOffer", "preArmedBefore", "prePreTid", "prePostTid",
    "preAwait", "drainedPre", "preSettleCount", "preInFlightAfter",
    "preDataAfter", "preWakeRefused", "armArmedBefore", "armOffers",
    "armProducerTid", "armPreTid", "armPostTid", "armAwait", "drainedArm",
    "armSettleCount", "armInFlightAfter", "armDataAfter", "armWakeRefused",
    "armOwnerArmedAfter", "spscArm1", "spscOffer1", "spscDeliver1",
    "spscProducerTid", "spscDelivererTid", "spscPumpTid", "spscPumpTaken",
    "spscQueuedAfter", "regMainClosedAfter", "spscArm2", "spscOffer2",
    "spscDeliver2", "spscPump2ItemDelta", "refOffer", "refWakeRefusedBefore",
    "refArmedBefore", "refWakeRefusedCount", "refOwnerResumed", "refOwnerPending",
    "refPostStopSpawn", "refPostStopAttach", "drainPhaseOpen",
    "drainPhaseClosing", "drainExtTid", "drainAEntryTid", "drainAResumeTid",
    "drainBTid", "drainADone", "drainBDone", "drainPostStopSpawn",
    "drainPostStopAttach", "drainStalePush", "drainStalePushItemDelta",
    "drainStaleRegClosed", "cancelWorkerTid", "cancelPreTid",
    "cancelCancellerTid", "cancelObserverPreTid", "cancelObserverTid",
    "cancelValue", "cancelOwnerResumed", "cancelOffer", "cancelArmedBefore",
    "cancelArmedAfter", "cancelWakeRefused", "done"]
  let line ← rowLine rec "li" keys
  say line
  return 0


end LaneIntegration

public def main (args : List String) : IO UInt32 := do
  match args with
  | "LI1" :: _ => LaneIntegration.runLI1
  | "LI2" :: _ => LaneIntegration.runLI2
  | "LI3" :: _ => LaneIntegration.runLI3
  | _ =>
      IO.println "li|usage=LI1|LI2|LI3"
      return 2
