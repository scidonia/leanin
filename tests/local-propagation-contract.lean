module

import LeanIn
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor

/-!
# Local propagation contract probes

Standalone public-API probes for `tests/local-propagation-contract.md`. The file is a container: the common prefix
holds the queue/record harness, and each row block between `-- @row LP<n>` and `-- @row-end LP<n>` is an isolated
program with its own `public def main`. `tests/local-propagation-contract.sh` extracts the common prefix plus one
row block into a temporary file, compiles it, and runs it.

Every row uses only pre-S2 public API and pre-S1 `Local` fields (`requestId`, `deadline`, `trace`), so each row
compiles unchanged at base `1640384ff664d64f75256c5df079621af6342efb`. Compiled lowering wraps the hidden
`__asyncLocal` and the authored push into the public route value `Machine.ContextRoute` and calls the existing
`Machine.awaitOp` (`{ «local» := __asyncLocal, push := push }` / `Machine.ContextRoute.mk __asyncLocal push`);
the specialized LeanIn `Awaitable` instance reads `route.«local»`, a low-priority generic compatibility
instance delegates to `route.push` ignoring the local, and the StdAsync generic instance ignores it. No live
clock, socket, network service, model, external filesystem value input or private helper is used.
-/

namespace LPCommon

/-- The identifying fields of a `Local` rendered for exact record assertions. -/
def localTag (l : LeanIn.Task.Local) : String :=
  s!"{l.requestId}:{l.trace}"

def errText (e : IO.Error) : String :=
  let s := match e with
    | .userError m => m
    | other => toString other
  ((s.replace "|" "/").replace "\n" " ").replace "\r" " "

def exceptLocalTag : Except IO.Error LeanIn.Task.Local → String
  | .ok l => localTag l
  | .error e => "error:" ++ errText e

def optLocalTag : Option LeanIn.Task.Local → String
  | none => "none"
  | some l => "some:" ++ localTag l

def optExceptLocalTag : Option (Except IO.Error LeanIn.Task.Local) → String
  | none => "none"
  | some r => exceptLocalTag r

/-- A public `Task.Item` queue: the push function the compiled machines receive, and the driver's fire loop. -/
structure Sink where
  items : Std.Mutex (List LeanIn.Task.Item)

def Sink.new : IO Sink := do
  pure { items := ← Std.Mutex.new ([] : List LeanIn.Task.Item) }

def Sink.push (s : Sink) (it : LeanIn.Task.Item) : BaseIO Unit :=
  s.items.atomically do set (it :: (← get))

def Sink.take (s : Sink) : IO (List LeanIn.Task.Item) :=
  s.items.atomically do
    let xs ← get
    set ([] : List LeanIn.Task.Item)
    return xs

def drainSink (s : Sink) : IO Unit := do
  let rec loop (fuel : Nat) : IO Unit := do
    match fuel with
    | 0 => pure ()
    | n + 1 =>
      let xs ← Sink.take s
      if xs.isEmpty then pure ()
      else
        for it in xs.reverse do
          LeanIn.Task.Item.fireWith it 0
        loop n
  loop 64

/-- Drive one compiled machine entry under `Async.withLocal entry` with a hand-driven queue, no executor thread. -/
def runMachine {α : Type} (entry : LeanIn.Task.Local)
    (build : (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Task.EAsync IO.Error α) :
    IO (Option (Except IO.Error α)) := do
  let cancel ← LeanIn.Task.Cancel.new
  let sink ← Sink.new
  let push := Sink.push sink
  let ctx := LeanIn.Task.Ctx.unbound cancel push
  let resultRef ← IO.mkRef (none : Option (Except IO.Error α))
  let wrapped := LeanIn.Task.Async.withLocal entry (build push)
  let _ ← wrapped.step (fun res _ => resultRef.set (some res)) ctx
  let rec pump (fuel : Nat) : IO Unit := do
    match ← resultRef.get with
    | some _ => pure ()
    | none =>
      match fuel with
      | 0 => pure ()
      | n + 1 =>
        let items ← Sink.take sink
        if items.isEmpty then pure ()
        else
          for it in items.reverse do
            LeanIn.Task.Item.fireWith it 0
          pump n
  pump 256
  resultRef.get

def showResult {α : Type} (render : α → String)
    (r : Option (Except IO.Error α)) : String :=
  match r with
  | none => "none"
  | some (.ok v) => render v
  | some (.error e) => "error:" ++ errText e

def entryLocal : LeanIn.Task.Local := { requestId := 11, trace := "lp-entry" }
def childSpan : LeanIn.Task.Local := { requestId := 33, trace := "lp-child" }

def offset (ms : Nat) : Std.Time.Millisecond.Offset :=
  Std.Time.Millisecond.Offset.ofNat ms

def emit (caseName : String) (fields : List (String × String)) : IO Unit := do
  let body := fields.foldl (fun acc (k, v) => acc ++ "|" ++ k ++ "=" ++ v) ""
  IO.println s!"record:localpropagation|case={caseName}{body}"
  (← IO.getStdout).flush

def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

structure Event where
  state : Std.Mutex Bool
  cv : Std.Condvar

def Event.new : IO Event := do
  pure { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

def refusalTag : LeanIn.Runtime.WorkerPlacementRefusal → String
  | .invalidWorker => "invalidWorker"
  | .foreignWorker => "foreignWorker"
  | .stoppedLane => "stoppedLane"

def waitOwnerTid {cap : Nat} (c : LeanIn.Runtime.Carriers cap) (worker : Nat) : IO Unit := do
  let mut found := false
  let mut fuel := 30000
  while !found && 0 < fuel do
    fuel := fuel - 1
    let obs ← LeanIn.Runtime.Carriers.loopObservations c
    match obs.find? (fun o => o.workerIndex == worker) with
    | some o =>
        match o.ownerTid with
        | some _ => found := true
        | none => IO.sleep 1
    | none => IO.sleep 1
  if !found then
    throw (IO.userError s!"carrier worker {worker} did not record an owner tid")

def spawnBodyWait {cap : Nat} (e : LeanIn.Runtime.Executor cap) (worker : Nat)
    (body : LeanIn.Task.Async Unit) : IO Unit := do
  let done ← Event.new
  let wrap : LeanIn.Task.Async Unit := do
    body
    LeanIn.Task.Async.ofIO (Event.signal done)
  match ← LeanIn.Runtime.Spawn.spawnOn e worker wrap with
  | .ok _ => Event.wait done
  | .error r => throw (IO.userError s!"spawnOn refused: {refusalTag r}")

def awaitPinnedRun {α : Type} (pc : LeanIn.Runtime.PinnedConn)
    (start : (Except IO.Error α → IO Unit) → IO Unit) :
    LeanIn.Runtime.Pinned (Except IO.Error α) := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf pc
    (fun resume => start (fun r => resume (.value r))) with
  | .value r => pure r
  | .error e => throw e
  | .abort e => throw e

end LPCommon

open LeanIn LPCommon

-- @row LP1
async def lp1ReadLocal (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Local := do
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return l

public def main : IO UInt32 := do
  try
    let observed := showResult localTag (← runMachine entryLocal (fun push => lp1ReadLocal push))

    -- Paired default-empty public-entry controls: direct public generated `run`, `spawn` and `spawnAwait`,
    -- direct public `LeanIn.Async.awaitOp`, and public `Task.Ctx.unbound` all observe the empty Local.
    let runRef ← IO.mkRef (none : Option (Except IO.Error LeanIn.Task.Local))
    lp1ReadLocal.run (fun _ => pure ())
      ({ done := fun l => runRef.set (some (.ok l)),
         fail := fun e => runRef.set (some (.error e)) } :
        LeanIn.Async.CompletionOf IO.Error LeanIn.Task.Local)
    let publicRun := optExceptLocalTag (← runRef.get)

    let sinkSpawn ← Sink.new
    let cell ← lp1ReadLocal.spawn (Sink.push sinkSpawn) (Sink.push sinkSpawn)
    drainSink sinkSpawn
    let spawnRef ← IO.mkRef (none : Option (Except IO.Error LeanIn.Task.Local))
    LeanIn.Runtime.RawCell.await cell (fun r => spawnRef.set (some r))
    let publicSpawn := optExceptLocalTag (← spawnRef.get)

    let sinkSpawnAwait ← Sink.new
    let spawnAwaitRef ← IO.mkRef (none : Option (Except IO.Error LeanIn.Task.Local))
    lp1ReadLocal.spawnAwait (Sink.push sinkSpawnAwait) (Sink.push sinkSpawnAwait)
      ({ done := fun l => spawnAwaitRef.set (some (.ok l)),
         fail := fun e => spawnAwaitRef.set (some (.error e)) } :
        LeanIn.Async.CompletionOf IO.Error LeanIn.Task.Local)
    drainSink sinkSpawnAwait
    let publicSpawnAwait := optExceptLocalTag (← spawnAwaitRef.get)

    let awaitRef ← IO.mkRef (none : Option LeanIn.Task.Local)
    LeanIn.Async.awaitOp (fun _ => pure ())
      (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
      (fun l => awaitRef.set (some l))
    let directAwaitOp := match ← awaitRef.get with
      | none => "none"
      | some l => localTag l

    let cancel ← LeanIn.Task.Cancel.new
    let unboundCtx := LeanIn.Task.Ctx.unbound cancel (fun _ => pure ())
    let unboundRef ← IO.mkRef (none : Option LeanIn.Task.Local)
    let _ ← (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local).step
      (fun l _ => unboundRef.set (some l)) unboundCtx
    let ctxUnbound := match ← unboundRef.get with
      | none => "none"
      | some l => localTag l

    emit "LP1" [("entry", localTag entryLocal), ("observed", observed),
      ("publicRun", publicRun), ("publicSpawn", publicSpawn),
      ("publicSpawnAwait", publicSpawnAwait), ("directAwaitOp", directAwaitOp),
      ("ctxUnbound", ctxUnbound)]
    return 0
  catch e =>
    IO.eprintln s!"LP1: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP1

-- @row LP2
async def lp2Body (push : LeanIn.Task.Item → BaseIO Unit)
    (span : LeanIn.Task.Local) : String × String := do
  let inner : LeanIn.Task.Local :=
    await (LeanIn.Async.awaitOp push
      (LeanIn.Task.Async.withLocal span LeanIn.Task.Async.«local»))
  let outer : LeanIn.Task.Local :=
    await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return (localTag inner, localTag outer)

public def main : IO UInt32 := do
  try
    match ← runMachine entryLocal (fun push => lp2Body push childSpan) with
    | some (.ok (inner, outer)) =>
        emit "LP2" [("entry", localTag entryLocal), ("span", localTag childSpan),
          ("scoped", inner), ("after", outer)]
    | some (.error e) =>
        emit "LP2" [("entry", localTag entryLocal), ("span", localTag childSpan),
          ("scoped", "error:" ++ errText e), ("after", "error:" ++ errText e)]
    | none =>
        emit "LP2" [("entry", localTag entryLocal), ("span", localTag childSpan),
          ("scoped", "none"), ("after", "none")]
    return 0
  catch e =>
    IO.eprintln s!"LP2: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP2

-- @row LP3
async def lp3Callee (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Local := do
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return l

async def lp3Parent (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Local := do
  let l : LeanIn.Task.Local := await (lp3Callee.run push)
  return l

public def main : IO UInt32 := do
  try
    let observed := showResult localTag (← runMachine entryLocal (fun push => lp3Parent push))
    emit "LP3" [("entry", localTag entryLocal), ("observed", observed)]
    return 0
  catch e =>
    IO.eprintln s!"LP3: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP3

-- @row LP4
async def lp4Child (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Local := do
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return l

async def lp4Parent (push : LeanIn.Task.Item → BaseIO Unit) : String := do
  -- Retained non-collapsed spawn+join: an intervening pure statement prevents the immediate collapse.
  let retainedCell := await (lp4Child.spawn push push)
  let _marker : Nat := 1
  let retained := await (LeanIn.Runtime.RawCell.await retainedCell)
  -- Explicit spawn-await.
  let explicit : LeanIn.Task.Local := await (lp4Child.spawnAwait push push)
  -- Immediate single-use bound spawn+join pair: adjacent, triggering the collapse lowering.
  let collapseCell := await (lp4Child.spawn push push)
  let collapsed := await (LeanIn.Runtime.RawCell.await collapseCell)
  return s!"{exceptLocalTag retained},{localTag explicit},{exceptLocalTag collapsed}"

public def main : IO UInt32 := do
  try
    let observed := showResult (fun s => s) (← runMachine entryLocal (fun push => lp4Parent push))
    emit "LP4" [("entry", localTag entryLocal), ("observed", observed)]
    return 0
  catch e =>
    IO.eprintln s!"LP4: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP4

-- @row LP5
async def lp5Body (push : LeanIn.Task.Item → BaseIO Unit)
    (seen : Std.Mutex (List String)) : String := do
  -- Invoked twice, so the callback is kept rather than inlined.
  callback readLocal : LeanIn.Task.Local := do
    let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
    (do seen.atomically do modify fun xs => xs ++ [localTag l])
    return l
  finally do
    let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
    (do seen.atomically do modify fun xs => xs ++ ["fin:" ++ localTag l])
    return ()
  let _a : LeanIn.Task.Local := await (callback readLocal)
  let _b : LeanIn.Task.Local := await (callback readLocal)
  return "done"

public def main : IO UInt32 := do
  try
    let seen ← Std.Mutex.new ([] : List String)
    let driver := showResult (fun s => "ok:" ++ s)
      (← runMachine entryLocal (fun push => lp5Body push seen))
    let xs ← seen.atomically do get
    let seenText := String.intercalate "," xs
    emit "LP5" [("entry", localTag entryLocal), ("driver", driver), ("seen", seenText)]
    return 0
  catch e =>
    IO.eprintln s!"LP5: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP5

-- @row LP6
async def lp6Body (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Option LeanIn.Task.Local := do
  let res : Option LeanIn.Task.Local :=
    await (LeanIn.Runtime.timeoutRaw push clock (offset 1000)
      (LeanIn.Async.Machine.awaitOp push LeanIn.Task.Async.«local»))
  return res

public def main : IO UInt32 := do
  try
    let hc ← LeanIn.Runtime.HarnessClock.new
    let clock := LeanIn.Runtime.HarnessClock.clock hc
    let observed := showResult optLocalTag
      (← runMachine entryLocal (fun push => lp6Body push clock))
    emit "LP6" [("entry", localTag entryLocal), ("observed", observed)]
    return 0
  catch e =>
    IO.eprintln s!"LP6: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP6

-- @row LP7
async def lp7PinnedMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Local := do
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return l

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let push := Runtime.sharedPush e
    let observedCell ← Std.Mutex.new (none : Option String)
    let unboundNewCell ← Std.Mutex.new (none : Option String)
    let unboundOpCell ← Std.Mutex.new (none : Option String)
    let publicRunCell ← Std.Mutex.new (none : Option String)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let addrText := match addr with
        | .v4 a => s!"127.0.0.1:{a.port}"
        | .v6 _ => "127.0.0.1:0"
      say s!"lp|ready={addrText}"
    let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let route := Runtime.PinnedConn.route pc
      let _ ← Runtime.PinnedConn.liftIO do
        let newCtx ← route.newOpCtx push
        unboundNewCell.atomically do set (some (localTag newCtx.«local»))
        let cancel ← LeanIn.Task.Cancel.new
        let opCtx := route.opCtx cancel push
        unboundOpCell.atomically do set (some (localTag opCtx.«local»))
      let res ← route.run (fun pc' =>
        LeanIn.Task.Async.withLocal entryLocal (lp7PinnedMachine pc' push))
      let observed := match res with
        | .ok l => localTag l
        | .error err => "error:" ++ errText err
      let _ ← Runtime.PinnedConn.liftIO do
        observedCell.atomically do set (some observed)
      let publicRes ← awaitPinnedRun pc (fun finish =>
        lp7PinnedMachine.run pc push
          ({ done := fun l => finish (.ok l), fail := fun err => finish (.error err) } :
            LeanIn.Async.CompletionOf IO.Error LeanIn.Task.Local))
      let publicTag := match publicRes with
        | .ok l => localTag l
        | .error err => "error:" ++ errText err
      let _ ← Runtime.PinnedConn.liftIO do
        publicRunCell.atomically do set (some publicTag)
      pure ()
    let _ ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler
    let observed := match ← observedCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    let unboundNew := match ← unboundNewCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    let unboundOp := match ← unboundOpCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    let publicRun := match ← publicRunCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    emit "LP7" [("entry", localTag entryLocal), ("observed", observed),
      ("unboundNew", unboundNew), ("unboundOp", unboundOp), ("publicRun", publicRun)]
    return 0
  catch e =>
    IO.eprintln s!"LP7: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP7

-- @row LP8
async def lp8PinnedMachine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (finSeen : Std.Mutex (List String)) :
    LeanIn.Task.Local := do
  finally do
    let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
    (do finSeen.atomically do modify fun xs => xs ++ ["fin:" ++ localTag l])
    return ()
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return l

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let push := Runtime.sharedPush e
    let bodyCell ← Std.Mutex.new (none : Option String)
    let finCell ← Std.Mutex.new (none : Option String)
    let publicBodyCell ← Std.Mutex.new (none : Option String)
    let publicFinCell ← Std.Mutex.new (none : Option String)
    let finRoute ← Std.Mutex.new ([] : List String)
    let finDirect ← Std.Mutex.new ([] : List String)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let addrText := match addr with
        | .v4 a => s!"127.0.0.1:{a.port}"
        | .v6 _ => "127.0.0.1:0"
      say s!"lp|ready={addrText}"
    let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let route := Runtime.PinnedConn.route pc
      let res ← route.run (fun pc' =>
        LeanIn.Task.Async.withLocal entryLocal (lp8PinnedMachine pc' push finRoute))
      let body := match res with
        | .ok l => localTag l
        | .error err => "error:" ++ errText err
      let finXs ← Runtime.PinnedConn.liftIO (finRoute.atomically do get)
      let _ ← Runtime.PinnedConn.liftIO do
        bodyCell.atomically do set (some body)
        finCell.atomically do set (some (String.intercalate "," finXs))
      let publicRes ← awaitPinnedRun pc (fun finish =>
        lp8PinnedMachine.run pc push finDirect
          ({ done := fun l => finish (.ok l), fail := fun err => finish (.error err) } :
            LeanIn.Async.CompletionOf IO.Error LeanIn.Task.Local))
      let publicBody := match publicRes with
        | .ok l => localTag l
        | .error err => "error:" ++ errText err
      let publicFinXs ← Runtime.PinnedConn.liftIO (finDirect.atomically do get)
      let _ ← Runtime.PinnedConn.liftIO do
        publicBodyCell.atomically do set (some publicBody)
        publicFinCell.atomically do set (some (String.intercalate "," publicFinXs))
      pure ()
    let _ ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler
    let body := match ← bodyCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    let fin := match ← finCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    let publicBody := match ← publicBodyCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    let publicFin := match ← publicFinCell.atomically do pure (← get) with
      | some s => s
      | none => "none"
    emit "LP8" [("entry", localTag entryLocal), ("body", body), ("fin", fin),
      ("publicBody", publicBody), ("publicFin", publicFin)]
    return 0
  catch e =>
    IO.eprintln s!"LP8: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP8

-- @row LP9
public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    match ← Runtime.WorkerBinding.forWorker e 0 with
    | .error r => throw (IO.userError s!"LP9: WorkerBinding.forWorker refused: {refusalTag r}")
    | .ok b =>
        let observedCell ← Std.Mutex.new (none : Option String)
        let controlCell ← Std.Mutex.new (none : Option String)
        let done ← Event.new
        let body : LeanIn.Task.Async Unit := do
          let readLocal : LeanIn.Task.Async LeanIn.Task.Local := LeanIn.Task.Async.«local»
          let runRes ← LeanIn.Task.Async.withLocal entryLocal
            (Runtime.WorkerBinding.run b readLocal)
          let observed := match runRes with
            | .ok l => localTag l
            | .error r => "refused:" ++ refusalTag r
          LeanIn.Task.Async.ofIO do
            observedCell.atomically do set (some observed)
          let startR ← LeanIn.Task.Async.ofIO (do
            let handler : Runtime.StreamMailbox.Job String String →
                LeanIn.Task.Async (Except IO.Error String) := fun _ => do
              let l ← LeanIn.Task.Async.«local»
              return .ok (localTag l)
            Runtime.StreamJobOwner.start b 1 handler)
          match startR with
          | .error r =>
              LeanIn.Task.Async.ofIO do
                controlCell.atomically do set (some ("refused:" ++ refusalTag r))
          | .ok owner =>
              let subR ← Runtime.StreamJobOwner.submit owner "job"
              match subR with
              | .submitted ticket =>
                  let ticketR ← Runtime.StreamMailbox.Ticket.await ticket
                  LeanIn.Task.Async.ofIO do
                    let control := match ticketR with
                      | .ok s => "ok:" ++ s
                      | .error err => "error:" ++ errText err
                    controlCell.atomically do set (some control)
                    Runtime.StreamJobOwner.close owner
              | .full =>
                  LeanIn.Task.Async.ofIO do
                    controlCell.atomically do set (some "full")
                    Runtime.StreamJobOwner.close owner
              | .closed =>
                  LeanIn.Task.Async.ofIO do
                    controlCell.atomically do set (some "closed")
              let _ ← Runtime.StreamJobOwner.awaitDone owner
              pure ()
          LeanIn.Task.Async.ofIO (Event.signal done)
        spawnBodyWait e 0 body
        let observed := match ← observedCell.atomically do pure (← get) with
          | some s => s
          | none => "none"
        let control := match ← controlCell.atomically do pure (← get) with
          | some s => s
          | none => "none"
        Runtime.Carriers.stop c
        Runtime.Carriers.join c
        emit "LP9" [("entry", localTag entryLocal), ("observed", observed), ("control", control)]
        return 0
  catch e =>
    IO.eprintln s!"LP9: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP9

-- @row LP10
public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    match ← Runtime.WorkerBinding.forWorker e 0 with
    | .error r => throw (IO.userError s!"LP10: WorkerBinding.forWorker refused: {refusalTag r}")
    | .ok b =>
        match ← Runtime.OwnerSession.new b (0 : Nat) with
        | .error r => throw (IO.userError s!"LP10: OwnerSession.new refused: {refusalTag r}")
        | .ok session =>
            let observedCell ← Std.Mutex.new (none : Option String)
            let done ← Event.new
            let body : LeanIn.Task.Async Unit := do
              let stepTask : LeanIn.Task.Async (Except Runtime.WorkerPlacementRefusal LeanIn.Task.Local) :=
                LeanIn.Task.Async.withLocal entryLocal
                  (Runtime.OwnerSession.step session (fun s => do
                    let l ← LeanIn.Task.Async.«local»
                    return (l, s + 1)))
              let res ← stepTask
              LeanIn.Task.Async.ofIO do
                let observed := match res with
                  | .ok l => localTag l
                  | .error r => "refused:" ++ refusalTag r
                observedCell.atomically do set (some observed)
                Event.signal done
            spawnBodyWait e 0 body
            let observed := match ← observedCell.atomically do pure (← get) with
              | some s => s
              | none => "none"
            Runtime.Carriers.stop c
            Runtime.Carriers.join c
            emit "LP10" [("entry", localTag entryLocal), ("observed", observed)]
            return 0
  catch e =>
    IO.eprintln s!"LP10: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP10


