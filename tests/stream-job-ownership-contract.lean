module

import LeanIn

/-!
# Stream job ownership contract driver

Standalone public-API-only caller for `tests/stream-job-ownership-contract.md`. It is compiled from
stdin by `tests/stream-job-ownership-contract.sh` against the tree it sits in, linked into a temporary
directory, and run once for the selected scenario (SJ1-SJ5). The driver prints exactly one
`sjo<N>|key=value|...` record line for the invocation; the fixture shell checks the record shape,
values and same-run controls. SJ6 is pure text and does not invoke this driver.
-/

open LeanIn

namespace StreamJobOwnershipContract

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def optNat : Option Nat → String
  | some n => toString n
  | none   => "none"

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def refusalName : Runtime.WorkerPlacementRefusal → String
  | .invalidWorker => "invalidWorker"
  | .foreignWorker => "foreignWorker"
  | .stoppedLane   => "stoppedLane"

private def refusalToken : Runtime.WorkerPlacementRefusal → String
  | r => "err:" ++ refusalName r

private def refusalUnit {α : Type} : Except Runtime.WorkerPlacementRefusal α → String
  | .ok _ => "ok"
  | .error r => refusalToken r

private def refusalValue {α : Type} (render : α → String) :
    Except Runtime.WorkerPlacementRefusal α → String
  | .ok v => "ok:" ++ render v
  | .error r => refusalToken r

private def errorKindName : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def exceptError {α : Type} (render : α → String) : Except IO.Error α → String
  | .ok v => "ok:" ++ render v
  | .error e => "err:" ++ errorKindName e ++ ":" ++ errorText e

private def submitText {β : Type} : Runtime.StreamMailbox.SubmitResult β → String
  | .submitted _ => "submitted"
  | .full => "full"
  | .closed => "closed"

private def submitTicket {β : Type} :
    Runtime.StreamMailbox.SubmitResult β → Option (Runtime.StreamMailbox.Ticket β)
  | .submitted ticket => some ticket
  | .full => none
  | .closed => none

private def ticketValue {β : Type} (render : β → String)
    (t : Runtime.StreamMailbox.Ticket β) : IO String := do
  match ← Runtime.StreamMailbox.Ticket.value? t with
  | none => pure "none"
  | some r => pure (exceptError render r)

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def awaitTicket {β : Type} (t : Runtime.StreamMailbox.Ticket β) :
    LeanIn.Task.Async (Except IO.Error β) :=
  Runtime.StreamMailbox.Ticket.await t

private def laneWorkerText : Option (Sched.Executor.OwnerToken × Nat) → String
  | some (_, w) => toString w
  | none => "none"

private def laneTokenSame {cap : Nat} (e : Runtime.Executor cap)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) : Bool :=
  match lane with
  | some (tok, _) => Sched.Executor.OwnerToken.same tok (Sched.Executor.ownerToken e)
  | none => false

private def bumpIO (m : Std.Mutex Nat) (n : Nat := 1) : IO Nat := do
  m.atomically do
    let x ← get
    set (x + n)
    pure (x + n)

private def getMutex (m : Std.Mutex Nat) : IO Nat := m.atomically do pure (← get)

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

private def countedTicketAwait {β : Type} (counter : Std.Mutex Nat)
    (ticket : Runtime.StreamMailbox.Ticket β) : LeanIn.Task.Async (Except IO.Error β) := do
  let v ← awaitTicket ticket
  let _ ← LeanIn.Task.Async.ofIO (bumpIO counter)
  pure v

private def spawnCountedWaiter {cap : Nat} (eC : Runtime.Executor cap)
    (counter : Std.Mutex Nat) (resultRef : Std.Mutex String) (doneEv : Event)
    (ticket : Runtime.StreamMailbox.Ticket String) : IO Unit := do
  let waiter : LeanIn.Task.Async Unit := do
    let v ← countedTicketAwait counter ticket
    LeanIn.Task.Async.ofIO do
      resultRef.atomically do set (exceptError (fun (s : String) => s) v)
      Event.signal doneEv
  match ← Runtime.Spawn.spawnOn eC 1 waiter with
  | .ok _ => pure ()
  | .error r => throw (IO.userError s!"SJ4 counted waiter spawnOn refused: {refusalName r}")

private def spawnRegisteredSentinel {cap : Nat} (eC : Runtime.Executor cap) (ev : Event) :
    IO Unit := do
  match ← Runtime.Spawn.spawnOn eC 1 (LeanIn.Task.Async.ofIO (Event.signal ev)) with
  | .ok _ => pure ()
  | .error r => throw (IO.userError s!"SJ4 sentinel spawnOn refused: {refusalName r}")

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (keys : List String) : IO Rec := do
  return { m := ← Std.Mutex.new (keys.map (fun k => (k, "none"))) }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := oneLine v
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none => throw (IO.userError s!"stream-job-ownership-contract: missing observation: {k}")

private def emitRecord (head : String) (r : Rec) (keys : List String) : IO Unit := do
  let mut line := head
  for k in keys do
    let v ← r.finding k
    if v.isEmpty then
      throw (IO.userError s!"stream-job-ownership-contract: record field {k} is empty")
    line := line ++ "|" ++ k ++ "=" ++ v
  say line

private def waitOwnerTid {cap : Nat} (c : Runtime.Carriers cap) (worker : Nat) : IO Nat := do
  let mut found : Option Nat := none
  let mut fuel := 30000
  while found.isNone && 0 < fuel do
    fuel := fuel - 1
    let obs ← Runtime.Carriers.loopObservations c
    match obs.find? (fun o => o.workerIndex == worker) with
    | some o =>
        match o.ownerTid with
        | some tid => found := some tid
        | none => IO.sleep 1
    | none => IO.sleep 1
  match found with
  | some tid => pure tid
  | none => throw (IO.userError s!"carrier worker {worker} did not record an owner tid")

private def waitOwnerTidN (rows : List Runtime.CarrierLoopObservation) (worker : Nat) : IO Nat := do
  match rows.find? (fun o => o.workerIndex == worker) with
  | some o =>
      match o.ownerTid with
      | some tid => pure tid
      | none => throw (IO.userError s!"carrier worker {worker} recorded no owner tid")
  | none => throw (IO.userError s!"carrier worker {worker} has no loop observation row")

private def requireTid (rows : List Runtime.CarrierLoopObservation) (worker : Nat)
    (tidText what : String) : IO Unit := do
  let want ← waitOwnerTidN rows worker
  if tidText != toString want then
    throw (IO.userError
      s!"assertion:tid: {what} tid {tidText} is not worker {worker}'s loop observation tid {want}")

private def spawnWait {cap : Nat} (e : Runtime.Executor cap) (worker : Nat)
    (body : LeanIn.Task.Async Unit) : IO Unit := do
  let done ← Event.new
  let wrap : LeanIn.Task.Async Unit := do
    body
    LeanIn.Task.Async.ofIO (Event.signal done)
  match ← Runtime.Spawn.spawnOn e worker wrap with
  | .ok _ => Event.wait done
  | .error r => throw (IO.userError s!"Spawn.spawnOn e {worker} refused: {refusalName r}")

private def awaitGateWaiter (j : LeanIn.Task.Join Unit) : IO Unit := do
  let mut fuel := 30000
  let mut n ← LeanIn.Task.Join.waiterCount j
  while n == 0 && 0 < fuel do
    fuel := fuel - 1
    IO.sleep 1
    n ← LeanIn.Task.Join.waiterCount j
  if n == 0 then
    throw (IO.userError "fixture gate waiter did not register")

private def resolveGate (j : LeanIn.Task.Join Unit) (push : LeanIn.Task.Item → BaseIO Unit) :
    IO Unit := do
  awaitGateWaiter j
  let _ ← LeanIn.Task.Join.resolveFirst? j push ()

private def runAsyncUnbound {α : Type} (a : LeanIn.Task.Async α) : IO (Option α) := do
  let cancel ← LeanIn.Task.Cancel.new
  let cell ← IO.mkRef (none : Option α)
  let ctx := LeanIn.Task.Ctx.unbound cancel (fun _ => pure ())
  a.step (fun v _ => do cell.set (some v)) ctx
  cell.get

private def refusalUnbound {α : Type} (a : LeanIn.Task.Async (Except Runtime.WorkerPlacementRefusal α)) :
    IO String := do
  match ← runAsyncUnbound a with
  | some r => pure (refusalValue (fun _ => "value") r)
  | none => pure "none"

-- =====================================================================================================
-- SJ1 — exact worker binding, current-carrier binding, placement and refusals
-- =====================================================================================================

private def runSJ1 : IO UInt32 := do
  let keys := ["forW1", "worker1", "forW3", "forW99", "run", "runWorker", "runTokenSame",
    "runTid", "runContWorker", "runTokenSameCont", "runContTid", "runBodyRuns",
    "runWorker0Runs", "spawnOnControl", "spawnOnControlWorker", "spawnOnControlTokenSame",
    "spawnOnControlTid", "currentAt1", "currentAt2", "currentAt2TokenSame", "currentAt2Tid",
    "currentWrongExec", "currentUnbound", "requireCurrentAt1", "requireCurrentAt2",
    "ownsCurrentAt1", "ownsCurrentAt2", "postStopForW", "postStopRun", "postStopRunBodyRuns",
    "postStopCurrent", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 3
    let c ← Runtime.startCarriers e 3
    let _ ← waitOwnerTid c 1
    let _ ← waitOwnerTid c 2
    let _ ← waitOwnerTid c 0

    let r1 ← Runtime.WorkerBinding.forWorker e 1
    rec.put "forW1" (refusalUnit r1)
    let r3 ← Runtime.WorkerBinding.forWorker e 3
    rec.put "forW3" (refusalUnit r3)
    let r99 ← Runtime.WorkerBinding.forWorker e 99
    rec.put "forW99" (refusalUnit r99)

    match r1 with
    | .error _ => rec.put "error" "forWorker e 1 refused"
    | .ok b1 =>
        rec.put "worker1" (toString (Runtime.WorkerBinding.worker b1))

        -- run body on worker 1 through b1.run; continuation gate captured with the body's own route.
        let bodyRuns ← Std.Mutex.new (0 : Nat)
        let bodyW0Runs ← Std.Mutex.new (0 : Nat)
        let gateCell ← LeanIn.Task.Join.new
        let gatePushM ← Std.Mutex.new (none : Option (LeanIn.Task.Item → BaseIO Unit))
        let gateReady ← Event.new
        let runDone ← Event.new
        let runBody : LeanIn.Task.Async String := do
          let tid ← LeanIn.Task.Async.ofIO tidNow
          let lane ← LeanIn.Task.Async.currentOwnerLane?
          rec.put "runWorker" (laneWorkerText lane)
          rec.put "runTokenSame" (boolText (laneTokenSame e lane))
          rec.put "runTid" (toString tid)
          let _ ← LeanIn.Task.Async.ofIO do
            let _ ← bumpIO bodyRuns
            match lane with
            | some (_, 0) => let _ ← bumpIO bodyW0Runs; pure ()
            | _ => pure ()
          let push ← LeanIn.Task.Async.push
          LeanIn.Task.Async.ofIO do
            gatePushM.atomically do set (some push)
            Event.signal gateReady
          let _ ← awaitJoin gateCell
          let contTid ← LeanIn.Task.Async.ofIO tidNow
          let contLane ← LeanIn.Task.Async.currentOwnerLane?
          LeanIn.Task.Async.ofIO do
            rec.put "runContWorker" (laneWorkerText contLane)
            rec.put "runTokenSameCont" (boolText (laneTokenSame e contLane))
            rec.put "runContTid" (toString contTid)
          pure "sjo1-body"

        let runCaller : LeanIn.Task.Async Unit := do
          let r ← b1.run runBody
          LeanIn.Task.Async.ofIO do
            rec.put "run" (refusalValue (fun v => v) r)
            Event.signal runDone

        let gateResolver : LeanIn.Task.Async Unit := do
          LeanIn.Task.Async.ofIO (Event.wait gateReady)
          let pushOpt ← LeanIn.Task.Async.ofIO do
            gatePushM.atomically do return (← get)
          match pushOpt with
          | none => LeanIn.Task.Async.ofIO (throw (IO.userError "no captured gate push"))
          | some push =>
              LeanIn.Task.Async.ofIO (resolveGate gateCell push)

        let _ ← Runtime.Spawn.spawnOn e 2 runCaller
        let _ ← Runtime.Spawn.spawnOn e 2 gateResolver
        Event.wait runDone

        -- Same-run affirmative control: existing Spawn.spawnOn on worker 1.
        let controlDone ← Event.new
        let controlBody : LeanIn.Task.Async Unit := do
          let tid ← LeanIn.Task.Async.ofIO tidNow
          let lane ← LeanIn.Task.Async.currentOwnerLane?
          LeanIn.Task.Async.ofIO do
            rec.put "spawnOnControlWorker" (laneWorkerText lane)
            rec.put "spawnOnControlTokenSame" (boolText (laneTokenSame e lane))
            rec.put "spawnOnControlTid" (toString tid)
            Event.signal controlDone
        let rc ← Runtime.Spawn.spawnOn e 1 controlBody
        rec.put "spawnOnControl" (refusalUnit rc)
        match rc with
        | .ok _ => Event.wait controlDone
        | .error _ => pure ()

        -- current / requireCurrent / ownsCurrent from worker 1 and worker 2 lanes.
        let at1Done ← Event.new
        spawnWait e 1 do
          let cur ← Runtime.WorkerBinding.current e
          rec.put "currentAt1" (refusalValue (fun b => toString (Runtime.WorkerBinding.worker b)) cur)
          let req ← b1.requireCurrent
          rec.put "requireCurrentAt1" (refusalUnit req)
          let owns ← b1.ownsCurrent
          rec.put "ownsCurrentAt1" (boolText owns)
          LeanIn.Task.Async.ofIO (Event.signal at1Done)
        Event.wait at1Done

        let at2Done ← Event.new
        spawnWait e 2 do
          let tid ← LeanIn.Task.Async.ofIO tidNow
          let lane ← LeanIn.Task.Async.currentOwnerLane?
          let cur ← Runtime.WorkerBinding.current e
          let req ← b1.requireCurrent
          let owns ← b1.ownsCurrent
          LeanIn.Task.Async.ofIO do
            rec.put "currentAt2" (refusalValue (fun b => toString (Runtime.WorkerBinding.worker b)) cur)
            rec.put "currentAt2TokenSame" (boolText (laneTokenSame e lane))
            rec.put "currentAt2Tid" (toString tid)
            rec.put "requireCurrentAt2" (refusalUnit req)
            rec.put "ownsCurrentAt2" (boolText owns)
            Event.signal at2Done
        Event.wait at2Done

        -- Wrong-executor control from a separate executor's lane.
        let eA ← Sched.Executor.new LeanIn.Task.Item 0 2
        let cA ← Runtime.startCarriers eA 2
        let _ ← waitOwnerTid cA 1
        let wrongDone ← Event.new
        spawnWait eA 0 do
          let cur ← Runtime.WorkerBinding.current e
          LeanIn.Task.Async.ofIO do
            rec.put "currentWrongExec" (refusalUnit cur)
            Event.signal wrongDone
        Event.wait wrongDone
        Runtime.Carriers.stop cA
        Runtime.Carriers.join cA

        -- Unbound synthetic context negative control.
        let cancel ← LeanIn.Task.Cancel.new
        let unboundCell ← IO.mkRef (none : Option (Except Runtime.WorkerPlacementRefusal Runtime.WorkerBinding))
        let unboundCtx := LeanIn.Task.Ctx.unbound cancel (fun _ => pure ())
        (Runtime.WorkerBinding.current e).step
          (fun v _ => do unboundCell.set (some v)) unboundCtx
        match ← unboundCell.get with
        | some v => rec.put "currentUnbound" (refusalUnit v)
        | none => rec.put "currentUnbound" "none"

        -- Stopped phase on a separate executor.
        let eStop ← Sched.Executor.new LeanIn.Task.Item 0 2
        let cStop ← Runtime.startCarriers eStop 2
        let _ ← waitOwnerTid cStop 1
        let rStopBind ← Runtime.WorkerBinding.forWorker eStop 1
        let inFlightStarted ← Event.new
        let inFlightRelease ← Event.new
        let inFlightDone ← Event.new
        let inFlight : LeanIn.Task.Async Unit := do
          LeanIn.Task.Async.ofIO (Event.signal inFlightStarted)
          LeanIn.Task.Async.ofIO (Event.wait inFlightRelease)
          let cur ← Runtime.WorkerBinding.current eStop
          LeanIn.Task.Async.ofIO do
            rec.put "postStopCurrent" (refusalUnit cur)
            Event.signal inFlightDone
        let _ ← Runtime.Spawn.spawnOn eStop 1 inFlight
        Event.wait inFlightStarted
        Sched.Executor.stop eStop
        let rStopFor ← Runtime.WorkerBinding.forWorker eStop 1
        rec.put "postStopForW" (refusalUnit rStopFor)
        let stopBodyRuns ← Std.Mutex.new (0 : Nat)
        let refusedBody : LeanIn.Task.Async Unit := do
          let _ ← LeanIn.Task.Async.ofIO (bumpIO stopBodyRuns)
          pure ()
        match rStopBind with
        | .ok bStop =>
            let runOut ← runAsyncUnbound (bStop.run refusedBody)
            match runOut with
            | some r => rec.put "postStopRun" (refusalUnit r)
            | none => rec.put "postStopRun" "none"
        | .error _ => rec.put "postStopRun" "none"
        Event.signal inFlightRelease
        Event.wait inFlightDone
        rec.put "postStopRunBodyRuns" (toString (← getMutex stopBodyRuns))
        Runtime.Carriers.stop cStop
        Runtime.Carriers.join cStop

        -- Bind recorded tid fields to the loop observation rows by worker index.
        let obs ← Runtime.Carriers.loopObservations c
        rec.put "runBodyRuns" (toString (← getMutex bodyRuns))
        rec.put "runWorker0Runs" (toString (← getMutex bodyW0Runs))
        let runWorkerV ← rec.finding "runWorker"
        if runWorkerV == "1" then
          requireTid obs 1 (← rec.finding "runTid") "run body"
        let contWorkerV ← rec.finding "runContWorker"
        if contWorkerV == "1" then
          requireTid obs 1 (← rec.finding "runContTid") "run continuation"
        let controlWorkerV ← rec.finding "spawnOnControlWorker"
        if controlWorkerV == "1" then
          requireTid obs 1 (← rec.finding "spawnOnControlTid") "spawnOn control"
        else
          throw (IO.userError "detector control: Spawn.spawnOn control did not run on worker 1")
        let currentAt2V ← rec.finding "currentAt2"
        if currentAt2V == "ok:2" then
          requireTid obs 2 (← rec.finding "currentAt2Tid") "currentAt2"
        let errField ← rec.finding "error"
        if errField == "none" then rec.put "error" "none"
        Runtime.Carriers.stop c
        Runtime.Carriers.join c
  catch err =>
    let text := oneLine (toString err)
    if text.startsWith "assertion:" then
      rec.put "error" text
    else
      rec.put "error" ("setup:" ++ text)
  emitRecord "sjo1" rec keys
  return 0

-- =====================================================================================================
-- SJ2 — owner session affinity, wrong-lane refusal, close admission and stop no-loss
-- =====================================================================================================

private def runSJ2 : IO UInt32 := do
  let keys := ["new", "worker", "wrongLane", "wrongRuns", "stateAfterWrong", "stepFrom2",
    "step1Worker", "step1TokenSame", "step1Tid", "step1Runs", "stateAfterStep1",
    "acceptedStart", "closeClosed", "postClose", "postCloseRuns", "acceptedAfterRelease",
    "acceptedRuns", "acceptedWorker", "acceptedTokenSame", "acceptedTid", "stateAfterClose",
    "stopAcceptedStart", "stopOutcome", "stopDeliveries", "stopPostRelease",
    "stopDeliveriesAfterRelease", "stopRunsAfterRelease", "stopStateAfter", "stopNew",
    "stopNewRuns", "stopIsClosed", "controlSpawnOn", "controlSpawnOnWorker",
    "controlSpawnOnTokenSame", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c ← Runtime.startCarriers e 2
    let _ ← waitOwnerTid c 1
    let _ ← waitOwnerTid c 0
    let eW ← Sched.Executor.new LeanIn.Task.Item 0 3
    let cW ← Runtime.startCarriers eW 3
    let _ ← waitOwnerTid cW 2
    let _ ← waitOwnerTid cW 1

    -- Affirmative control on e worker 1.
    let controlDone ← Event.new
    let controlBody : LeanIn.Task.Async Unit := do
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "controlSpawnOnWorker" (laneWorkerText lane)
        rec.put "controlSpawnOnTokenSame" (boolText (laneTokenSame e lane))
        Event.signal controlDone
    let rc ← Runtime.Spawn.spawnOn e 1 controlBody
    rec.put "controlSpawnOn" (refusalUnit rc)
    match rc with
    | .ok _ => Event.wait controlDone
    | .error _ => pure ()

    let rb ← Runtime.WorkerBinding.forWorker e 1
    match rb with
    | .error _ =>
        rec.put "new" "none"
        rec.put "error" "WorkerBinding.forWorker e 1 refused"
    | .ok b1 =>
        let rs ← Runtime.OwnerSession.new b1 (0 : Nat)
        rec.put "new" (refusalUnit rs)
        match rs with
        | .error _ => rec.put "worker" "none"
        | .ok s =>
            rec.put "worker" (toString (Runtime.OwnerSession.worker s))
            let wrongRuns ← Std.Mutex.new (0 : Nat)
            spawnWait eW 2 do
              let closure : Nat → LeanIn.Task.Async (Nat × Nat) := fun _ => do
                let _ ← LeanIn.Task.Async.ofIO (bumpIO wrongRuns)
                pure (1, 1)
              let r ← Runtime.OwnerSession.stepOnOwner s closure
              LeanIn.Task.Async.ofIO do
                rec.put "wrongLane" (refusalUnit r)
            rec.put "wrongRuns" (toString (← getMutex wrongRuns))
            -- Read-only step observes that the wrong-lane closure did not mutate state.
            spawnWait eW 2 do
              let r ← Runtime.OwnerSession.step s (fun st => pure (st, st))
              LeanIn.Task.Async.ofIO do
                match r with
                | .ok v => rec.put "stateAfterWrong" (toString v)
                | .error _ => rec.put "stateAfterWrong" "none"

            let step1Runs ← Std.Mutex.new (0 : Nat)
            spawnWait eW 2 do
              let r ← Runtime.OwnerSession.step s (fun st => do
                let tid ← LeanIn.Task.Async.ofIO tidNow
                let lane ← LeanIn.Task.Async.currentOwnerLane?
                let _ ← LeanIn.Task.Async.ofIO (bumpIO step1Runs)
                LeanIn.Task.Async.ofIO do
                  rec.put "step1Worker" (laneWorkerText lane)
                  rec.put "step1TokenSame" (boolText (laneTokenSame e lane))
                  rec.put "step1Tid" (toString tid)
                pure (st + 1, st + 1))
              LeanIn.Task.Async.ofIO do
                match r with
                | .ok v =>
                    rec.put "stepFrom2" ("ok:" ++ toString v)
                    rec.put "stateAfterStep1" (toString v)
                | .error _ =>
                    rec.put "stepFrom2" "none"
                    rec.put "stateAfterStep1" "none"
            rec.put "step1Runs" (toString (← getMutex step1Runs))
            -- Close phase: an accepted gated step yields on an owner-lane gate, admission closes, post-close
            -- step is refused, and the accepted step still runs to completion on the owner lane.
            let acceptedStartEv ← Event.new
            let acceptedDoneEv ← Event.new
            let closeGateCell ← LeanIn.Task.Join.new
            let closeGatePushM ← Std.Mutex.new (none : Option (LeanIn.Task.Item → BaseIO Unit))
            let acceptedRuns ← Std.Mutex.new (0 : Nat)
            let postCloseRuns ← Std.Mutex.new (0 : Nat)
            let acceptedStep : LeanIn.Task.Async Unit := do
              let r ← Runtime.OwnerSession.step s (fun st => do
                let tid ← LeanIn.Task.Async.ofIO tidNow
                let lane ← LeanIn.Task.Async.currentOwnerLane?
                let _ ← LeanIn.Task.Async.ofIO do
                  let _ ← bumpIO acceptedRuns
                  rec.put "acceptedWorker" (laneWorkerText lane)
                  rec.put "acceptedTokenSame" (boolText (laneTokenSame e lane))
                  rec.put "acceptedTid" (toString tid)
                let push ← LeanIn.Task.Async.resumeShared
                LeanIn.Task.Async.ofIO do
                  closeGatePushM.atomically do set (some push)
                  Event.signal acceptedStartEv
                let _ ← awaitJoin closeGateCell
                pure (st + 1, st + 1))
              LeanIn.Task.Async.ofIO do
                match r with
                | .ok v =>
                    rec.put "acceptedAfterRelease" ("ok:" ++ toString v)
                    rec.put "stateAfterClose" (toString v)
                | .error _ =>
                    rec.put "acceptedAfterRelease" "none"
                    rec.put "stateAfterClose" "none"
                Event.signal acceptedDoneEv

            let _ ← Runtime.Spawn.spawnOn eW 2 acceptedStep
            Event.wait acceptedStartEv
            rec.put "acceptedStart" "yes"
            Runtime.OwnerSession.close s
            let closedNow ← Runtime.OwnerSession.isClosed? s
            rec.put "closeClosed" (boolText closedNow)
            spawnWait eW 2 do
              let r ← Runtime.OwnerSession.step s (fun st => do
                let _ ← LeanIn.Task.Async.ofIO (bumpIO postCloseRuns)
                pure (1, st + 1))
              LeanIn.Task.Async.ofIO do
                rec.put "postClose" (refusalUnit r)
            rec.put "postCloseRuns" (toString (← getMutex postCloseRuns))
            let pushOpt ← closeGatePushM.atomically do return (← get)
            match pushOpt with
            | some push =>
                let _ ← LeanIn.Task.Join.resolveFirst? closeGateCell push ()
            | none => throw (IO.userError "no close gate push")
            Event.wait acceptedDoneEv
            rec.put "acceptedRuns" (toString (← getMutex acceptedRuns))
            -- Stop phase on a fresh executor/session.
            let eStop ← Sched.Executor.new LeanIn.Task.Item 0 2
            let cStop ← Runtime.startCarriers eStop 2
            let _ ← waitOwnerTid cStop 1
            let _ ← waitOwnerTid cStop 0
            let rbStop ← Runtime.WorkerBinding.forWorker eStop 1
            match rbStop with
            | .error _ => throw (IO.userError "stop binding refused")
            | .ok bStop =>
                let rsStop ← Runtime.OwnerSession.new bStop (0 : Nat)
                match rsStop with
                | .error _ => throw (IO.userError "stop session refused")
                | .ok sStop =>
                    let stopStartEv ← Event.new
                    let stopGateCell ← LeanIn.Task.Join.new
                    let stopGatePushM ← Std.Mutex.new (none : Option (LeanIn.Task.Item → BaseIO Unit))
                    let stopOutcomeRef ← Std.Mutex.new "none"
                    let stopDeliveries ← Std.Mutex.new (0 : Nat)
                    let stopRunsAfter ← Std.Mutex.new (0 : Nat)
                    let stopClosureReturned ← Event.new
                    let stopSettledEv ← Event.new

                    -- Wrapper step on worker 0 submits the gated session step; its result continuation runs on
                    -- the owner lane after the stop settlement and records the delivered outcome.
                    let stopStepWrapper : LeanIn.Task.Async Unit := do
                      let r ← Runtime.OwnerSession.step sStop (fun st => do
                        let tid ← LeanIn.Task.Async.ofIO tidNow
                        let lane ← LeanIn.Task.Async.currentOwnerLane?
                        let push ← LeanIn.Task.Async.push
                        LeanIn.Task.Async.ofIO do
                          rec.put "stopStateAfter" (toString st)
                          stopGatePushM.atomically do set (some push)
                          Event.signal stopStartEv
                        let _ ← awaitJoin stopGateCell
                        let _ ← LeanIn.Task.Async.ofIO (bumpIO stopRunsAfter)
                        LeanIn.Task.Async.ofIO do
                          Event.signal stopClosureReturned
                        pure (st + 1, st + 1))
                      LeanIn.Task.Async.ofIO do
                        match r with
                        | .ok _ => pure ()
                        | .error e =>
                            let v := refusalToken e
                            stopOutcomeRef.atomically do set v
                            let _ ← bumpIO stopDeliveries
                            Event.signal stopSettledEv
                    let _ ← Runtime.Spawn.spawnOn eStop 0 stopStepWrapper
                    Event.wait stopStartEv
                    rec.put "stopAcceptedStart" "yes"

                    -- A fixture-owned blocking stop hook ordered after the session's own registration keeps the
                    -- owner carrier alive until the gate release is queued to its local route.
                    let hookHeld ← Event.new
                    let hookRelease ← Event.new
                    let blockItem := LeanIn.Task.Item.ofAction (do
                      Event.signal hookHeld
                      Event.wait hookRelease)
                    let stopCap := Sched.Executor.ownerStop eStop (Sched.Executor.workerId eStop 1)
                    match ← Sched.Executor.OwnerStop.register stopCap blockItem with
                    | none => throw (IO.userError "fixture keep-alive stop hook was refused")
                    | some _ => pure ()
                    Sched.Executor.stop eStop
                    Event.wait stopSettledEv
                    rec.put "stopOutcome" (← stopOutcomeRef.atomically do pure (← get))
                    rec.put "stopDeliveries" (toString (← getMutex stopDeliveries))
                    Event.wait hookHeld

                    let pushOpt ← stopGatePushM.atomically do return (← get)
                    match pushOpt with
                    | none => throw (IO.userError "no stop gate push")
                    | some push => resolveGate stopGateCell push
                    Event.signal hookRelease
                    Event.wait stopClosureReturned
                    rec.put "stopPostRelease" (← stopOutcomeRef.atomically do pure (← get))
                    rec.put "stopDeliveriesAfterRelease" (toString (← getMutex stopDeliveries))
                    rec.put "stopRunsAfterRelease" (toString (← getMutex stopRunsAfter))

                    let stopNewRuns ← Std.Mutex.new (0 : Nat)
                    spawnWait eW 2 do
                      let r ← Runtime.OwnerSession.step sStop (fun st => do
                        let _ ← LeanIn.Task.Async.ofIO (bumpIO stopNewRuns)
                        pure (1, st + 1))
                      LeanIn.Task.Async.ofIO do
                        rec.put "stopNew" (refusalUnit r)
                    rec.put "stopNewRuns" (toString (← getMutex stopNewRuns))
                    let closedStop ← Runtime.OwnerSession.isClosed? sStop
                    rec.put "stopIsClosed" (boolText closedStop)
                    Runtime.Carriers.stop cStop
                    Runtime.Carriers.join cStop

            -- Bind recorded tids to loop observation rows.
            let obs ← Runtime.Carriers.loopObservations c
            for pair in [("step1Worker", "step1Tid"), ("acceptedWorker", "acceptedTid")] do
              if (← rec.finding pair.1) == "1" then
                requireTid obs 1 (← rec.finding pair.2) pair.1
            if (← rec.finding "controlSpawnOnWorker") == "1" then
              pure ()
            else
              throw (IO.userError "detector control: controlSpawnOn did not run on worker 1")
            rec.put "error" "none"
            Runtime.Carriers.stop cW
            Runtime.Carriers.join cW
            Runtime.Carriers.stop c
            Runtime.Carriers.join c
  catch err =>
    let text := oneLine (toString err)
    if text.startsWith "assertion:" then
      rec.put "error" text
    else
      rec.put "error" ("setup:" ++ text)
  emitRecord "sjo2" rec keys
  return 0

-- =====================================================================================================
-- SJ3 — chosen-worker stream-job placement and StreamMailbox semantics
-- =====================================================================================================

private def runSJ3 : IO UInt32 := do
  let keys := ["forW1", "start", "ownerWorker", "blockerStarted", "blockerHeld",
    "submitStepWorker", "acceptedSubmit", "fullTry", "blockerReleased", "gateStarted",
    "gateTicket", "gateWorker", "gateTokenSame", "gateTid", "secondSubmit", "secondTicket",
    "secondWorker", "secondTokenSame", "secondTid", "jobRuns", "worker0JobRuns",
    "worker1JobRuns", "worker2JobRuns", "awaitDoneAfterClose", "controlSpawnOn",
    "controlWorker", "controlTokenSame", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 3
    let c ← Runtime.startCarriers e 3
    let _ ← waitOwnerTid c 0
    let _ ← waitOwnerTid c 1
    let _ ← waitOwnerTid c 2
    let rb ← Runtime.WorkerBinding.forWorker e 1
    rec.put "forW1" (refusalUnit rb)
    match rb with
    | .error _ => rec.put "error" "WorkerBinding.forWorker e 1 refused"
    | .ok b1 =>
        -- Fixture-owned blocker holds worker 1's home lane busy so the owner loop item admitted behind it
        -- cannot run until laneGate is released.
        let blockerStartedEv ← Event.new
        let laneGateEv ← Event.new
        let blockerBody : LeanIn.Task.Async Unit := do
          LeanIn.Task.Async.ofIO do
            Event.signal blockerStartedEv
            Event.wait laneGateEv
        match ← Runtime.Spawn.spawnOn e 1 blockerBody with
        | .ok _ => pure ()
        | .error r =>
            throw (IO.userError s!"SJ3 lane blocker Spawn.spawnOn e 1 refused: {refusalName r}")
        Event.wait blockerStartedEv
        rec.put "blockerStarted" "yes"

        let gateStartedEv ← Event.new
        let jobRuns ← Std.Mutex.new (0 : Nat)
        let w0Runs ← Std.Mutex.new (0 : Nat)
        let w1Runs ← Std.Mutex.new (0 : Nat)
        let w2Runs ← Std.Mutex.new (0 : Nat)
        let handler : Runtime.StreamMailbox.Job String String →
            LeanIn.Task.Async (Except IO.Error String) := fun job => do
          let payload := Runtime.StreamMailbox.Job.payload job
          let tid ← LeanIn.Task.Async.ofIO tidNow
          let lane ← LeanIn.Task.Async.currentOwnerLane?
          LeanIn.Task.Async.ofIO do
            let _ ← bumpIO jobRuns
            match lane with
            | some (_, 0) => let _ ← bumpIO w0Runs; pure ()
            | some (_, 1) => let _ ← bumpIO w1Runs; pure ()
            | some (_, 2) => let _ ← bumpIO w2Runs; pure ()
            | _ => pure ()
            if payload == "gate" then
              rec.put "gateWorker" (laneWorkerText lane)
              rec.put "gateTokenSame" (boolText (laneTokenSame e lane))
              rec.put "gateTid" (toString tid)
              Event.signal gateStartedEv
            else
              rec.put "secondWorker" (laneWorkerText lane)
              rec.put "secondTokenSame" (boolText (laneTokenSame e lane))
              rec.put "secondTid" (toString tid)
          pure (.ok ("sjo3-" ++ payload))
        let rs ← Runtime.StreamJobOwner.start b1 1 handler
        rec.put "start" (refusalUnit rs)
        match rs with
        | .error _ => rec.put "error" "StreamJobOwner.start refused"
        | .ok owner =>
            rec.put "ownerWorker" (toString (Runtime.StreamJobOwner.worker owner))
            let gateTicketRef ← Std.Mutex.new (none : Option (Runtime.StreamMailbox.Ticket String))
            let fullDone ← Event.new
            -- Worker-2 step: submit gate then the full probe while worker 1's home lane blocker still holds.
            spawnWait e 2 do
              let lane ← LeanIn.Task.Async.currentOwnerLane?
              let r1 ← LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.trySubmit owner "gate")
              LeanIn.Task.Async.ofIO do
                rec.put "submitStepWorker" (laneWorkerText lane)
                rec.put "acceptedSubmit" (submitText r1)
              match submitTicket r1 with
              | some t =>
                  LeanIn.Task.Async.ofIO (gateTicketRef.atomically do set (some t))
                  let r2 ← LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.trySubmit owner "full")
                  LeanIn.Task.Async.ofIO do
                    rec.put "fullTry" (submitText r2)
                    rec.put "blockerHeld" "yes"
                    Event.signal laneGateEv
                    rec.put "blockerReleased" "yes"
                    Event.signal fullDone
              | none =>
                  LeanIn.Task.Async.ofIO do
                    rec.put "fullTry" "none"
                    rec.put "blockerHeld" "no"
                    Event.signal laneGateEv
                    rec.put "blockerReleased" "yes"
                    Event.signal fullDone
            Event.wait fullDone
            Event.wait gateStartedEv
            rec.put "gateStarted" "yes"
            let gateTicketOpt ← gateTicketRef.atomically do return (← get)
            match gateTicketOpt with
            | none => throw (IO.userError "gate ticket missing")
            | some tGate =>
                spawnWait e 2 do
                  let v ← awaitTicket tGate
                  LeanIn.Task.Async.ofIO do
                    rec.put "gateTicket" (exceptError (fun s => s) v)
            -- Worker-2 step: submit next and await its ticket.
            let secondDone ← Event.new
            let secondBody : LeanIn.Task.Async Unit := do
              let r ← Runtime.StreamJobOwner.submit owner "next"
              LeanIn.Task.Async.ofIO do
                rec.put "secondSubmit" (submitText r)
              match submitTicket r with
              | some t =>
                  let v ← awaitTicket t
                  LeanIn.Task.Async.ofIO do
                    rec.put "secondTicket" (exceptError (fun s => s) v)
                    Event.signal secondDone
              | none =>
                  LeanIn.Task.Async.ofIO do
                    rec.put "secondTicket" "none"
                    Event.signal secondDone
            let _ ← Runtime.Spawn.spawnOn e 2 secondBody
            Event.wait secondDone
            Runtime.StreamJobOwner.close owner
            spawnWait e 2 do
              let doneR ← Runtime.StreamJobOwner.awaitDone owner
              LeanIn.Task.Async.ofIO do
                match doneR with
                | .ok () => rec.put "awaitDoneAfterClose" "ok"
                | .error e =>
                    rec.put "awaitDoneAfterClose" (exceptError (fun (_ : Unit) => "unit") (.error e))
            rec.put "jobRuns" (toString (← getMutex jobRuns))
            rec.put "worker0JobRuns" (toString (← getMutex w0Runs))
            rec.put "worker1JobRuns" (toString (← getMutex w1Runs))
            rec.put "worker2JobRuns" (toString (← getMutex w2Runs))

        -- Same-run control on worker 0.
        let controlDone ← Event.new
        let controlBody : LeanIn.Task.Async Unit := do
          let lane ← LeanIn.Task.Async.currentOwnerLane?
          LeanIn.Task.Async.ofIO do
            rec.put "controlWorker" (laneWorkerText lane)
            rec.put "controlTokenSame" (boolText (laneTokenSame e lane))
            Event.signal controlDone
        let rc ← Runtime.Spawn.spawnOn e 0 controlBody
        rec.put "controlSpawnOn" (refusalUnit rc)
        match rc with
        | .ok _ => Event.wait controlDone
        | .error _ => pure ()
        let obs ← Runtime.Carriers.loopObservations c
        if (← rec.finding "gateWorker") == "1" then
          requireTid obs 1 (← rec.finding "gateTid") "gate job"
        if (← rec.finding "secondWorker") == "1" then
          requireTid obs 1 (← rec.finding "secondTid") "second job"
        if (← rec.finding "controlWorker") == "0" then
          pure ()
        else
          throw (IO.userError "detector control: control spawn did not run on worker 0")
        rec.put "error" "none"
        Runtime.Carriers.stop c
        Runtime.Carriers.join c
  catch err =>
    let text := oneLine (toString err)
    if text.startsWith "assertion:" then
      rec.put "error" text
    else
      rec.put "error" ("setup:" ++ text)
  emitRecord "sjo3" rec keys
  return 0

-- =====================================================================================================
-- SJ4 — stream-job graceful close, cancel and executor-stop no-loss/first-wins
-- =====================================================================================================

private def runSJ4 : IO UInt32 := do
  let keys := ["closeSubmit", "closeTryAfter", "closeSubmitAfter", "closeTickets", "closeDone",
    "closeJobRuns", "closeDeliveries", "closeOnce", "cancelSubmit", "cancelStarted",
    "cancelTickets", "cancelAgain", "cancelPostReleaseTickets", "cancelDeliveriesAfterRelease",
    "cancelDone", "cancelTryAfter", "cancelSubmitAfter", "stopSubmit", "stopStarted",
    "stopTickets", "stopPostReleaseTickets", "stopDeliveriesAfterRelease", "stopDone",
    "stopTryAfter", "stopSubmitAfter", "controlPreStop", "controlPreStopDone", "error"]
  let rec ← Rec.new keys
  try
    -- Shared orchestrator executor so blocking waits never sit on the chosen job worker.
    let eC ← Sched.Executor.new LeanIn.Task.Item 0 2
    let cC ← Runtime.startCarriers eC 2
    let _ ← waitOwnerTid cC 0
    let _ ← waitOwnerTid cC 1

    -- ---------------- Close phase ----------------
    let e1 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c1 ← Runtime.startCarriers e1 2
    let _ ← waitOwnerTid c1 1
    let rb1 ← Runtime.WorkerBinding.forWorker e1 1
    match rb1 with
    | .error _ => throw (IO.userError "close phase binding refused")
    | .ok b1 =>
        let closeStarted ← Event.new
        let closeRelease ← Event.new
        let closeRuns ← Std.Mutex.new (0 : Nat)
        let handler : Runtime.StreamMailbox.Job String String →
            LeanIn.Task.Async (Except IO.Error String) := fun job => do
          let payload := Runtime.StreamMailbox.Job.payload job
          LeanIn.Task.Async.ofIO (do let _ ← bumpIO closeRuns)
          if payload == "close-1" then
            LeanIn.Task.Async.ofIO do
              Event.signal closeStarted
              Event.wait closeRelease
          pure (.ok ("sjo4-" ++ payload))
        let rs ← Runtime.StreamJobOwner.start b1 4 handler
        match rs with
        | .error _ => throw (IO.userError "close phase owner start refused")
        | .ok owner =>
            let closeDoneEv ← Event.new
            let closeDeliv1 ← Std.Mutex.new (0 : Nat)
            let closeDeliv2 ← Std.Mutex.new (0 : Nat)
            let closeRes1 ← Std.Mutex.new "none"
            let closeRes2 ← Std.Mutex.new "none"
            let closeW1Done ← Event.new
            let closeW2Done ← Event.new
            let closeRegistered ← Event.new
            let closeBody : LeanIn.Task.Async Unit := do
              let r1 ← Runtime.StreamJobOwner.submit owner "close-1"
              let r2 ← Runtime.StreamJobOwner.submit owner "close-2"
              let t1 := submitTicket r1
              let t2 := submitTicket r2
              LeanIn.Task.Async.ofIO do
                rec.put "closeSubmit" (submitText r1 ++ "," ++ submitText r2)
                Event.wait closeStarted
              match t1, t2 with
              | some a, some b =>
                  -- Register both counted ticket waiters before the phase action closes admission.
                  LeanIn.Task.Async.ofIO do
                    spawnCountedWaiter eC closeDeliv1 closeRes1 closeW1Done a
                    spawnCountedWaiter eC closeDeliv2 closeRes2 closeW2Done b
                    spawnRegisteredSentinel eC closeRegistered
                    Event.wait closeRegistered
                  LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.close owner)
                  let tryAfter ← LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.trySubmit owner "after-close")
                  let subAfter ← Runtime.StreamJobOwner.submit owner "after-close"
                  LeanIn.Task.Async.ofIO do
                    rec.put "closeTryAfter" (submitText tryAfter)
                    rec.put "closeSubmitAfter" (submitText subAfter)
                    Runtime.StreamJobOwner.close owner
                    rec.put "closeOnce" "yes"
                    Event.signal closeRelease
                    Event.wait closeW1Done
                    Event.wait closeW2Done
                  let va ← LeanIn.Task.Async.ofIO (closeRes1.atomically do return (← get))
                  let vb ← LeanIn.Task.Async.ofIO (closeRes2.atomically do return (← get))
                  let doneR ← Runtime.StreamJobOwner.awaitDone owner
                  LeanIn.Task.Async.ofIO do
                    rec.put "closeTickets" (va ++ "," ++ vb)
                    rec.put "closeDeliveries"
                      (toString (← getMutex closeDeliv1) ++ "," ++ toString (← getMutex closeDeliv2))
                    rec.put "closeDone" (match doneR with
                      | .ok () => "ok"
                      | .error e => exceptError (fun (_ : Unit) => "unit") (.error e))
                    rec.put "closeJobRuns" (toString (← getMutex closeRuns))
                    Event.signal closeDoneEv
              | _, _ =>
                  LeanIn.Task.Async.ofIO do
                    Runtime.StreamJobOwner.close owner
                    Event.signal closeRelease
                    rec.put "closeTickets" "none"
                    rec.put "closeDeliveries" "none,none"
                    rec.put "closeDone" "none"
                    Event.signal closeDoneEv
            let _ ← Runtime.Spawn.spawnOn eC 0 closeBody
            Event.wait closeDoneEv
            Runtime.Carriers.stop c1
            Runtime.Carriers.join c1

    -- ---------------- Cancel phase ----------------
    let e2 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c2 ← Runtime.startCarriers e2 2
    let _ ← waitOwnerTid c2 1
    let rb2 ← Runtime.WorkerBinding.forWorker e2 1
    match rb2 with
    | .error _ => throw (IO.userError "cancel phase binding refused")
    | .ok b2 =>
        let cancelStarted ← Event.new
        let cancelRelease ← Event.new
        let handler : Runtime.StreamMailbox.Job String String →
            LeanIn.Task.Async (Except IO.Error String) := fun job => do
          let payload := Runtime.StreamMailbox.Job.payload job
          if payload == "cancel-1" then
            LeanIn.Task.Async.ofIO do
              Event.signal cancelStarted
              Event.wait cancelRelease
          pure (.ok ("sjo4-" ++ payload))
        let rs ← Runtime.StreamJobOwner.start b2 4 handler
        match rs with
        | .error _ => throw (IO.userError "cancel phase owner start refused")
        | .ok owner =>
            let cancelDoneEv ← Event.new
            let cancelDeliv1 ← Std.Mutex.new (0 : Nat)
            let cancelDeliv2 ← Std.Mutex.new (0 : Nat)
            let cancelRes1 ← Std.Mutex.new "none"
            let cancelRes2 ← Std.Mutex.new "none"
            let cancelW1Done ← Event.new
            let cancelW2Done ← Event.new
            let cancelRegistered ← Event.new
            let cancelBody : LeanIn.Task.Async Unit := do
              let r1 ← Runtime.StreamJobOwner.submit owner "cancel-1"
              let r2 ← Runtime.StreamJobOwner.submit owner "cancel-2"
              let t1 := submitTicket r1
              let t2 := submitTicket r2
              LeanIn.Task.Async.ofIO do
                rec.put "cancelSubmit" (submitText r1 ++ "," ++ submitText r2)
                Event.wait cancelStarted
                rec.put "cancelStarted" "yes"
              match t1, t2 with
              | some a, some b =>
                  LeanIn.Task.Async.ofIO do
                    spawnCountedWaiter eC cancelDeliv1 cancelRes1 cancelW1Done a
                    spawnCountedWaiter eC cancelDeliv2 cancelRes2 cancelW2Done b
                    spawnRegisteredSentinel eC cancelRegistered
                    Event.wait cancelRegistered
                  LeanIn.Task.Async.ofIO do
                    Runtime.StreamJobOwner.cancel owner
                    Runtime.StreamJobOwner.cancel owner
                    rec.put "cancelAgain" "ok"
                    Event.wait cancelW1Done
                    Event.wait cancelW2Done
                  let ha ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) a)
                  let hb ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) b)
                  LeanIn.Task.Async.ofIO do
                    rec.put "cancelTickets" (ha ++ "," ++ hb)
                    Event.signal cancelRelease
                  let pa ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) a)
                  let pb ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) b)
                  let doneR ← Runtime.StreamJobOwner.awaitDone owner
                  let tryAfter ← LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.trySubmit owner "after-cancel")
                  let subAfter ← Runtime.StreamJobOwner.submit owner "after-cancel"
                  LeanIn.Task.Async.ofIO do
                    rec.put "cancelPostReleaseTickets" (pa ++ "," ++ pb)
                    rec.put "cancelDeliveriesAfterRelease"
                      (toString (← getMutex cancelDeliv1) ++ "," ++ toString (← getMutex cancelDeliv2))
                    rec.put "cancelDone" (match doneR with
                      | .ok () => "ok"
                      | .error e => exceptError (fun (_ : Unit) => "unit") (.error e))
                    rec.put "cancelTryAfter" (submitText tryAfter)
                    rec.put "cancelSubmitAfter" (submitText subAfter)
                    Event.signal cancelDoneEv
              | _, _ =>
                  LeanIn.Task.Async.ofIO do
                    Runtime.StreamJobOwner.cancel owner
                    Event.signal cancelRelease
                    rec.put "cancelTickets" "none"
                    rec.put "cancelPostReleaseTickets" "none"
                    rec.put "cancelDeliveriesAfterRelease" "none,none"
                    rec.put "cancelDone" "none"
                    Event.signal cancelDoneEv
            let _ ← Runtime.Spawn.spawnOn eC 0 cancelBody
            Event.wait cancelDoneEv
            Runtime.Carriers.stop c2
            Runtime.Carriers.join c2

    -- ---------------- Stop phase ----------------
    let e3 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c3 ← Runtime.startCarriers e3 2
    let _ ← waitOwnerTid c3 1
    let rb3 ← Runtime.WorkerBinding.forWorker e3 1
    match rb3 with
    | .error _ => throw (IO.userError "stop phase binding refused")
    | .ok b3 =>
        let stopStarted ← Event.new
        let stopReleaseCell ← LeanIn.Task.Join.new
        let stopReleasePushM ← Std.Mutex.new (none : Option (LeanIn.Task.Item → BaseIO Unit))
        let handler : Runtime.StreamMailbox.Job String String →
            LeanIn.Task.Async (Except IO.Error String) := fun job => do
          let payload := Runtime.StreamMailbox.Job.payload job
          if payload == "stop-1" then
            let push ← LeanIn.Task.Async.resumeShared
            LeanIn.Task.Async.ofIO do
              stopReleasePushM.atomically do set (some push)
              Event.signal stopStarted
            let _ ← awaitJoin stopReleaseCell
          pure (.ok ("sjo4-" ++ payload))
        let rs ← Runtime.StreamJobOwner.start b3 4 handler
        match rs with
        | .error _ => throw (IO.userError "stop phase owner start refused")
        | .ok owner =>
            let stopDoneEv ← Event.new
            let stopDeliv1 ← Std.Mutex.new (0 : Nat)
            let stopDeliv2 ← Std.Mutex.new (0 : Nat)
            let stopRes1 ← Std.Mutex.new "none"
            let stopRes2 ← Std.Mutex.new "none"
            let stopW1Done ← Event.new
            let stopW2Done ← Event.new
            let stopRegistered ← Event.new
            let stopBody : LeanIn.Task.Async Unit := do
              -- Pre-stop control job completes before stop and keeps its handler result.
              let rp ← Runtime.StreamJobOwner.submit owner "pre"
              match submitTicket rp with
              | some tp =>
                  let _ ← awaitTicket tp
                  let vp ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) tp)
                  LeanIn.Task.Async.ofIO do
                    rec.put "controlPreStop" vp
                    rec.put "controlPreStopDone" "ok"
              | none =>
                  LeanIn.Task.Async.ofIO do
                    rec.put "controlPreStop" "none"
                    rec.put "controlPreStopDone" "none"
              let r1 ← Runtime.StreamJobOwner.submit owner "stop-1"
              let r2 ← Runtime.StreamJobOwner.submit owner "stop-2"
              let t1 := submitTicket r1
              let t2 := submitTicket r2
              LeanIn.Task.Async.ofIO do
                rec.put "stopSubmit" (submitText r1 ++ "," ++ submitText r2)
                Event.wait stopStarted
                rec.put "stopStarted" "yes"
              match t1, t2 with
              | some a, some b =>
                  -- Register both counted ticket waiters before the executor stop settles them.
                  LeanIn.Task.Async.ofIO do
                    spawnCountedWaiter eC stopDeliv1 stopRes1 stopW1Done a
                    spawnCountedWaiter eC stopDeliv2 stopRes2 stopW2Done b
                    spawnRegisteredSentinel eC stopRegistered
                    Event.wait stopRegistered
                    Sched.Executor.stop e3
                    Event.wait stopW1Done
                    Event.wait stopW2Done
                  let ha ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) a)
                  let hb ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) b)
                  LeanIn.Task.Async.ofIO do
                    rec.put "stopTickets" (ha ++ "," ++ hb)
                    let pushOpt ← stopReleasePushM.atomically do return (← get)
                    match pushOpt with
                    | some push =>
                        let _ ← LeanIn.Task.Join.resolveFirst? stopReleaseCell push ()
                        pure ()
                    | none => pure ()
                  let pa ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) a)
                  let pb ← LeanIn.Task.Async.ofIO (ticketValue (fun s => s) b)
                  let doneR ← Runtime.StreamJobOwner.awaitDone owner
                  let tryAfter ← LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.trySubmit owner "after-stop")
                  let subAfter ← Runtime.StreamJobOwner.submit owner "after-stop"
                  LeanIn.Task.Async.ofIO do
                    rec.put "stopPostReleaseTickets" (pa ++ "," ++ pb)
                    rec.put "stopDeliveriesAfterRelease"
                      (toString (← getMutex stopDeliv1) ++ "," ++ toString (← getMutex stopDeliv2))
                    rec.put "stopDone" (match doneR with
                      | .ok () => "ok"
                      | .error e => exceptError (fun (_ : Unit) => "unit") (.error e))
                    rec.put "stopTryAfter" (submitText tryAfter)
                    rec.put "stopSubmitAfter" (submitText subAfter)
                    Event.signal stopDoneEv
              | _, _ =>
                  LeanIn.Task.Async.ofIO do
                    Sched.Executor.stop e3
                    rec.put "stopTickets" "none"
                    rec.put "stopPostReleaseTickets" "none"
                    rec.put "stopDeliveriesAfterRelease" "none,none"
                    rec.put "stopDone" "none"
                    Event.signal stopDoneEv
            let _ ← Runtime.Spawn.spawnOn eC 0 stopBody
            Event.wait stopDoneEv
            Runtime.Carriers.stop c3
            Runtime.Carriers.join c3

    Runtime.Carriers.stop cC
    Runtime.Carriers.join cC
    rec.put "error" "none"
  catch err =>
    let text := oneLine (toString err)
    if text.startsWith "assertion:" then
      rec.put "error" text
    else
      rec.put "error" ("setup:" ++ text)
  emitRecord "sjo4" rec keys
  return 0

-- =====================================================================================================
-- SJ5 — carrier-group/Pinned handler composition
-- =====================================================================================================

private partial def readPinnedLine (pc : Runtime.PinnedConn) (acc : String) :
    Runtime.Pinned String := do
  let lines := acc.splitOn "\n"
  if lines.length > 1 then
    return lines.headD acc
  match ← Runtime.PinnedConn.recv pc 4096 with
  | some bytes => readPinnedLine pc (acc ++ String.fromUTF8! bytes)
  | none => return (acc.splitOn "\n").headD acc

private def runSJ5 (announcePath : String) : IO UInt32 := do
  let keys := ["handlerLane", "binding", "bindingWorker", "bindingTokenSame", "bindingOwns",
    "session", "sessionWorker", "sessionStep", "sessionStepWorker", "sessionStepTokenSame",
    "jobWorker", "job", "jobExecWorker", "jobExecTokenSame", "jobExecTid",
    "jobExecWorker0Runs", "jobExecWorker1Runs", "handlerTotalRuns", "handlerWorker0Runs",
    "handlerWorker1Runs", "groupOutcome", "reply", "controlSpawnOn", "controlWorker",
    "controlTokenSame", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 2
    let hooks ← Runtime.Hooks.new
    let jobRuns0 ← Std.Mutex.new (0 : Nat)
    let jobRuns1 ← Std.Mutex.new (0 : Nat)
    let handlerRuns0 ← Std.Mutex.new (0 : Nat)
    let handlerRuns1 ← Std.Mutex.new (0 : Nat)
    let handlerTotal ← Std.Mutex.new (0 : Nat)

    let handlerJob : Runtime.StreamMailbox.Job String String →
        LeanIn.Task.Async (Except IO.Error String) := fun job => do
      let payload := Runtime.StreamMailbox.Job.payload job
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        match lane with
        | some (_, 0) => let _ ← bumpIO jobRuns0; pure ()
        | some (_, 1) => let _ ← bumpIO jobRuns1; pure ()
        | _ => pure ()
        rec.put "jobExecWorker" (laneWorkerText lane)
        rec.put "jobExecTokenSame" (boolText (laneTokenSame e lane))
        rec.put "jobExecTid" (toString tid)
      pure (.ok ("sjo5-" ++ payload))

    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ =>
      IO.FS.writeFile ⟨announcePath⟩ (toString addr ++ "\n")

    let handlerAsync : LeanIn.Task.Async String := do
      -- Observe the handler's own owner lane.
      let hLane ← LeanIn.Task.Async.currentOwnerLane?
      let hWorker := match hLane with
        | some (_, w) => w
        | none => 999
      let _ ← LeanIn.Task.Async.ofIO do
        rec.put "handlerLane" (toString hWorker)
        let _ ← bumpIO handlerTotal
        match hLane with
        | some (_, 0) => let _ ← bumpIO handlerRuns0; pure ()
        | some (_, 1) => let _ ← bumpIO handlerRuns1; pure ()
        | _ => pure ()
      -- Current-handler binding.
      let cur ← Runtime.WorkerBinding.current e
      let _ ← LeanIn.Task.Async.ofIO do
        match cur with
        | .ok b =>
            rec.put "binding" "ok"
            rec.put "bindingWorker" (toString (Runtime.WorkerBinding.worker b))
            rec.put "bindingTokenSame" (boolText (laneTokenSame e hLane))
        | .error r =>
            rec.put "binding" (refusalToken r)
            rec.put "bindingWorker" "none"
            rec.put "bindingTokenSame" "no"
      let ownsText ← match cur with
        | .error _ => pure "no"
        | .ok b =>
            let owns ← Runtime.WorkerBinding.ownsCurrent b
            pure (boolText owns)
      let _ ← LeanIn.Task.Async.ofIO (rec.put "bindingOwns" ownsText)

      -- OwnerSession on the observed current binding.
      let sessionOut ← match cur with
        | .error _ => pure (none : Option (Runtime.OwnerSession Nat))
        | .ok b =>
            match ← LeanIn.Task.Async.ofIO (Runtime.OwnerSession.new b (0 : Nat)) with
            | .ok sess => pure (some sess)
            | .error _ => pure none
      let _ ← LeanIn.Task.Async.ofIO do
        match sessionOut with
        | some sess =>
            rec.put "session" "ok"
            rec.put "sessionWorker" (toString (Runtime.OwnerSession.worker sess))
        | none =>
            rec.put "session" "none"
            rec.put "sessionWorker" "none"
      let _ ← match sessionOut with
        | none => pure ()
        | some sess =>
            let stepR ← Runtime.OwnerSession.step sess (fun st => do
              let lane ← LeanIn.Task.Async.currentOwnerLane?
              LeanIn.Task.Async.ofIO do
                rec.put "sessionStepWorker" (laneWorkerText lane)
                rec.put "sessionStepTokenSame" (boolText (laneTokenSame e lane))
              pure ("sjo5-session", st + 1))
            LeanIn.Task.Async.ofIO do
              match stepR with
              | .ok v => rec.put "sessionStep" ("ok:" ++ v)
              | .error r => rec.put "sessionStep" (refusalToken r)

      -- Chosen-worker job owner on explicit worker 1.
      let b1 ← LeanIn.Task.Async.ofIO (Runtime.WorkerBinding.forWorker e 1)
      let _ ← match b1 with
        | .error _ =>
            LeanIn.Task.Async.ofIO do
              rec.put "jobWorker" "none"
              rec.put "job" "none"
              rec.put "jobExecWorker" "none"
              rec.put "jobExecTokenSame" "no"
              rec.put "jobExecTid" "none"
        | .ok binding1 =>
            let startR ← LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.start binding1 1 handlerJob)
            match startR with
            | .error r =>
                LeanIn.Task.Async.ofIO do
                  rec.put "jobWorker" "none"
                  rec.put "job" (refusalToken r)
                  rec.put "jobExecWorker" "none"
                  rec.put "jobExecTokenSame" "no"
                  rec.put "jobExecTid" "none"
            | .ok owner =>
                LeanIn.Task.Async.ofIO (rec.put "jobWorker"
                  (toString (Runtime.StreamJobOwner.worker owner)))
                let subR ← Runtime.StreamJobOwner.submit owner "job"
                match subR with
                | .submitted ticket =>
                    let ticketR ← awaitTicket ticket
                    LeanIn.Task.Async.ofIO do
                      match ticketR with
                      | .ok v => rec.put "job" ("ok:" ++ v)
                      | .error err =>
                          rec.put "job" (exceptError (fun (_ : String) => "unit") (.error err))
                    LeanIn.Task.Async.ofIO (Runtime.StreamJobOwner.close owner)
                    let _ ← Runtime.StreamJobOwner.awaitDone owner
                    pure ()
                | .full =>
                    LeanIn.Task.Async.ofIO do
                      rec.put "job" "none"
                      rec.put "jobExecWorker" "none"
                      rec.put "jobExecTokenSame" "no"
                      rec.put "jobExecTid" "none"
                | .closed =>
                    LeanIn.Task.Async.ofIO do
                      rec.put "job" "none"
                      rec.put "jobExecWorker" "none"
                      rec.put "jobExecTokenSame" "no"
                      rec.put "jobExecTid" "none"
      pure (s!"sjo5-reply:{hWorker}")

    let body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let _request ← readPinnedLine pc ""
      let route := Runtime.PinnedConn.route pc
      let result ← route.run (fun _pc =>
        LeanIn.Task.EAsync.ofAsync handlerAsync)
      match result with
      | .ok replyStr =>
          let _ ← Runtime.PinnedConn.liftIO (rec.put "reply" ("ok:" ++ replyStr))
          Runtime.PinnedConn.sendAll pc #[((replyStr ++ "\n").toUTF8)]
      | .error err => throw err

    let result ← Runtime.serveGroupCarriers e hooks 2 (Runtime.loopback 0) (some 1) true announce body
    match result with
    | (carriers, outcome) =>
        rec.put "groupOutcome" (match outcome with
          | .ok () => "ok"
          | .error e => exceptError (fun (_ : Unit) => "unit") (.error e))
        -- Same-run control on a separate fresh executor's worker 0.
        let eC ← Sched.Executor.new LeanIn.Task.Item 0 2
        let cC ← Runtime.startCarriers eC 2
        let _ ← waitOwnerTid cC 0
        let controlDone ← Event.new
        spawnWait eC 0 do
          let lane ← LeanIn.Task.Async.currentOwnerLane?
          LeanIn.Task.Async.ofIO do
            rec.put "controlWorker" (laneWorkerText lane)
            rec.put "controlTokenSame" (boolText (laneTokenSame eC lane))
            Event.signal controlDone
        Event.wait controlDone
        rec.put "controlSpawnOn" "ok"
        Runtime.Carriers.stop cC
        Runtime.Carriers.join cC
        rec.put "jobExecWorker0Runs" (toString (← getMutex jobRuns0))
        rec.put "jobExecWorker1Runs" (toString (← getMutex jobRuns1))
        rec.put "handlerTotalRuns" (toString (← getMutex handlerTotal))
        rec.put "handlerWorker0Runs" (toString (← getMutex handlerRuns0))
        rec.put "handlerWorker1Runs" (toString (← getMutex handlerRuns1))
        rec.put "error" "none"
  catch err =>
    let text := oneLine (toString err)
    if text.startsWith "assertion:" then
      rec.put "error" text
    else
      rec.put "error" ("setup:" ++ text)
  emitRecord "sjo5" rec keys
  return 0


end StreamJobOwnershipContract

public def main (args : List String) : IO UInt32 :=
  match args with
  | ["SJ1"] => StreamJobOwnershipContract.runSJ1
  | ["SJ2"] => StreamJobOwnershipContract.runSJ2
  | ["SJ3"] => StreamJobOwnershipContract.runSJ3
  | ["SJ4"] => StreamJobOwnershipContract.runSJ4
  | ["SJ5", announcePath] => StreamJobOwnershipContract.runSJ5 announcePath
  | _ => do
      IO.eprintln "usage: stream-job-ownership-contract SJ1|SJ2|SJ3|SJ4|SJ5 <announce-path>"
      return 2
