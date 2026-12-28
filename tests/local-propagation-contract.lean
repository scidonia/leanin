module

import LeanIn
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Async.Service

/-!
# Local propagation contract probes

Standalone public-API probes for `tests/local-propagation-contract.md`. The file is a container: the common prefix
holds the queue/record harness, and each row block between `-- @row LP<n>` and `-- @row-end LP<n>` is an isolated
program with its own `public def main`. `tests/local-propagation-contract.sh` extracts the common prefix plus one
row block into a temporary file, compiles it, and runs it.

LP1–LP11 use only public API present at base `1640384ff664d64f75256c5df079621af6342efb` and the `Local`
fields present there (`requestId`, `deadline`, `trace`), so those rows compile unchanged at that base. LP12
is the Service local-aware new-surface row using the additive `HandlerWithLocal`/`Handler.machineWithLocal`/
`Service.handlerWithLocal`/`Service.newWithLocal`/`runWithLocal`/`runWithAbort` arity surface that is absent at
base and does not compile there. Compiled
lowering wraps the hidden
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

def boolText (b : Bool) : String := if b then "yes" else "no"

def setObs (m : Std.Mutex (Option String)) (v : String) : IO Unit := do
  m.atomically do set (some v)

def getObs (m : Std.Mutex (Option String)) : IO String := do
  m.atomically do pure ((← get).getD "none")

def faultTag {ε : Type} : LeanIn.Async.Service.Fault ε → String
  | .handler _ => "handler"
  | .publish _ => "publish"

partial def pumpSinkUntil {α : Type} (sink : Sink) (cell : IO.Ref (Option α))
    (fuel : Nat) : IO Bool := do
  if (← cell.get).isSome then pure true
  else
    match fuel with
    | 0 => pure false
    | n + 1 =>
        let xs ← Sink.take sink
        if xs.isEmpty then pure (← cell.get).isSome
        else
          for it in xs.reverse do
            LeanIn.Task.Item.fireWith it 0
          pumpSinkUntil sink cell n

def driveService {Req Res ε : Type} (sink : Sink) (entry : LeanIn.Task.Local)
    (svc : LeanIn.Async.Service.Service Req Res ε) (req : Req) :
    IO (String × Bool × Nat) := do
  let push := Sink.push sink
  let cancel ← LeanIn.Task.Cancel.new
  let ctx := LeanIn.Task.Ctx.unbound cancel push
  let acceptRef ← IO.mkRef (none : Option LeanIn.Async.Service.AcceptResult)
  let _ ← (LeanIn.Task.Async.withLocal entry
    (LeanIn.Async.Service.accept svc req)).step
    (fun r _ => acceptRef.set (some r)) ctx
  let acceptTag := match ← acceptRef.get with
    | some (.accepted _) => "accepted"
    | some .full => "full"
    | some .closed => "closed"
    | none => "none"
  let drainRef ← IO.mkRef (none : Option Unit)
  let _ ← (LeanIn.Task.Async.withLocal entry
    (LeanIn.Async.Service.drain svc)).step
    (fun _ _ => drainRef.set (some ())) ctx
  let drained ← pumpSinkUntil sink drainRef 2048
  let outstanding ← LeanIn.Async.Service.outstanding svc
  pure (acceptTag, drained, outstanding)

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

-- @row LP11
async def lp11Machine (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (bodyCell : Std.Mutex (Option String)) : String := do
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  (do bodyCell.atomically do set (some (localTag l)))
  return "ok"

public def main : IO UInt32 := do
  try
    let faults ← Std.Mutex.new ([] : List String)
    let onFault : LeanIn.Async.Service.Fault IO.Error → IO Unit := fun f =>
      faults.atomically do modify fun xs => xs ++ [faultTag f]
    let entry := entryLocal
    let empty : LeanIn.Task.Local := {}
    let publishLocal (cell : Std.Mutex (Option String)) :
        String → LeanIn.Task.EAsync IO.Error Unit := fun _res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO (setObs cell (localTag l))
    let publishTagged (cell : Std.Mutex (Option String)) :
        String → LeanIn.Task.EAsync IO.Error Unit := fun res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO (setObs cell (localTag l ++ res))
    let publishFolded (cell : Std.Mutex (Option String)) :
        String → LeanIn.Task.EAsync IO.Error Unit := fun res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO (setObs cell (res ++ ":" ++ localTag l))

    let sink1 ← Sink.new
    let bodyCell ← Std.Mutex.new (none : Option String)
    let pubCell ← Std.Mutex.new (none : Option String)
    let handler1 : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.machine (fun push _acc done =>
        lp11Machine.run () push bodyCell done)
    let svc1 ← LeanIn.Async.Service.new handler1 (publishLocal pubCell) onFault
      (Sink.push sink1) 4
    let (acc1, drained1, out1) ← driveService sink1 entry svc1 "main"
    let published ← getObs pubCell
    let legacyMachine ← getObs bodyCell

    let sink2 ← Sink.new
    let ioPubCell ← Std.Mutex.new (none : Option String)
    let handler2 : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.io (fun _acc => pure "ok")
    let svc2 ← LeanIn.Async.Service.new handler2 (publishTagged ioPubCell) onFault
      (Sink.push sink2) 4
    let (acc2, drained2, out2) ← driveService sink2 empty svc2 "io"
    let ioPublished ← getObs ioPubCell

    let sink3 ← Sink.new
    let defaultPubCell ← Std.Mutex.new (none : Option String)
    let handler3 : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.io (fun _acc => pure "ok")
    let svc3 ← LeanIn.Async.Service.new handler3 (publishLocal defaultPubCell) onFault
      (Sink.push sink3) 4
    let (acc3, drained3, out3) ← driveService sink3 empty svc3 "default"
    let defaultPublished ← getObs defaultPubCell

    let sink4 ← Sink.new
    let braceCell ← Std.Mutex.new (none : Option String)
    let handler4 : LeanIn.Async.Service.Handler String String :=
      { run := fun _push _acc done => done.done "ok" }
    let svc4 ← LeanIn.Async.Service.new handler4 (publishFolded braceCell) onFault
      (Sink.push sink4) 4
    let (acc4, drained4, out4) ← driveService sink4 empty svc4 "brace"
    let braceForm ← getObs braceCell

    let sink5 ← Sink.new
    let angleCell ← Std.Mutex.new (none : Option String)
    let handler5 : LeanIn.Async.Service.Handler String String :=
      ⟨fun _push _acc done => done.done "ok"⟩
    let svc5 ← LeanIn.Async.Service.new handler5 (publishFolded angleCell) onFault
      (Sink.push sink5) 4
    let (acc5, drained5, out5) ← driveService sink5 empty svc5 "angle"
    let angleForm ← getObs angleCell

    -- Per-entry accept Local: one service receives two accepts under different `withLocal` values.
    -- The first accept starts the dispatcher under localA; the second happens after the first entry's
    -- publication has completed under localB. Each publication must observe its own accept Local.
    let localA : LeanIn.Task.Local := { requestId := 22, trace := "lp-A" }
    let localB : LeanIn.Task.Local := { requestId := 44, trace := "lp-B" }
    let sinkPE ← Sink.new
    let pubA ← IO.mkRef (none : Option String)
    let pubB ← IO.mkRef (none : Option String)
    let publishPE : String → LeanIn.Task.EAsync IO.Error Unit := fun res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO do
          let tag := localTag l ++ "=" ++ res
          if res == "A" then pubA.set (some tag) else pubB.set (some tag)
    let handlerPE : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.io (fun acc => pure acc.payload.payload)
    let svcPE ← LeanIn.Async.Service.new handlerPE publishPE onFault (Sink.push sinkPE) 4
    let acceptUnder (loc : LeanIn.Task.Local) (req : String) : IO String := do
      let push := Sink.push sinkPE
      let cancel ← LeanIn.Task.Cancel.new
      let ctx := LeanIn.Task.Ctx.unbound cancel push
      let ref ← IO.mkRef (none : Option LeanIn.Async.Service.AcceptResult)
      let _ ← (LeanIn.Task.Async.withLocal loc
        (LeanIn.Async.Service.accept svcPE req)).step (fun r _ => ref.set (some r)) ctx
      match ← ref.get with
      | some (.accepted _) => pure "accepted"
      | some .full => pure "full"
      | some .closed => pure "closed"
      | none => pure "none"
    let accPEA ← acceptUnder localA "A"
    let pumpPEA ← pumpSinkUntil sinkPE pubA 2048
    let perEntryA ← pubA.get
    let accPEB ← acceptUnder localB "B"
    let pumpPEB ← pumpSinkUntil sinkPE pubB 2048
    let perEntryB ← pubB.get
    let perEntryDrained ← do
      let push := Sink.push sinkPE
      let cancel ← LeanIn.Task.Cancel.new
      let ctx := LeanIn.Task.Ctx.unbound cancel push
      let drainRef ← IO.mkRef (none : Option Unit)
      let _ ← (LeanIn.Async.Service.drain svcPE).step (fun _ _ => drainRef.set (some ())) ctx
      pumpSinkUntil sinkPE drainRef 2048
    let perEntryOutstanding ← LeanIn.Async.Service.outstanding svcPE
    let perEntryLifecycle :=
      if accPEA == "accepted" && accPEB == "accepted" && pumpPEA && pumpPEB &&
          perEntryDrained && perEntryOutstanding == 0 then "ok" else "bad"

    let okCase (a : String) (d : Bool) (o : Nat) : Bool :=
      a == "accepted" && d && o == 0
    let lifecycle :=
      if okCase acc1 drained1 out1 && okCase acc2 drained2 out2 &&
          okCase acc3 drained3 out3 && okCase acc4 drained4 out4 &&
          okCase acc5 drained5 out5 then "ok" else "bad"
    let fs ← faults.atomically do get
    let faultText := if fs.isEmpty then "none" else String.intercalate "," fs
    emit "LP11" [("entry", localTag entry), ("published", published),
      ("legacyMachine", legacyMachine), ("ioPublished", ioPublished),
      ("defaultPublished", defaultPublished), ("braceForm", braceForm),
      ("angleForm", angleForm), ("lifecycle", lifecycle),
      ("perEntryA", (perEntryA.getD "none")), ("perEntryB", (perEntryB.getD "none")),
      ("perEntryLifecycle", perEntryLifecycle), ("faults", faultText)]
    return 0
  catch e =>
    IO.eprintln s!"LP11: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP11

-- @row LP12
async def lp12Machine (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (bodyCell : Std.Mutex (Option String)) (payload : String) : String := do
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  (do bodyCell.atomically do set (some (localTag l)))
  return "ok:" ++ payload

public def main : IO UInt32 := do
  try
    let faults ← Std.Mutex.new ([] : List String)
    let onFault : LeanIn.Async.Service.Fault IO.Error → IO Unit := fun f =>
      faults.atomically do modify fun xs => xs ++ [faultTag f]
    let entry := entryLocal
    let empty : LeanIn.Task.Local := {}
    let publishLocal (cell : Std.Mutex (Option String)) :
        String → LeanIn.Task.EAsync IO.Error Unit := fun _res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO (setObs cell (localTag l))
    let publishTagged (cell : Std.Mutex (Option String)) :
        String → LeanIn.Task.EAsync IO.Error Unit := fun res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO (setObs cell (localTag l ++ res))
    let publishFolded (cell : Std.Mutex (Option String)) :
        String → LeanIn.Task.EAsync IO.Error Unit := fun res =>
      LeanIn.Task.EAsync.ofAsync do
        let l ← LeanIn.Task.Async.«local»
        LeanIn.Task.Async.ofIO (setObs cell (res ++ ":" ++ localTag l))

    let sink1 ← Sink.new
    let bodyCell ← Std.Mutex.new (none : Option String)
    let pubCell ← Std.Mutex.new (none : Option String)
    let handler1 : LeanIn.Async.Service.HandlerWithLocal String String :=
      LeanIn.Async.Service.Handler.machineWithLocal
        (fun loc push acc done =>
          lp12Machine.runWithAbort () loc push bodyCell acc.payload.payload done
            LeanIn.Async.AbortDestination.unscoped)
    let svc1 ← LeanIn.Async.Service.newWithLocal handler1 (publishLocal pubCell) onFault
      (Sink.push sink1) 4
    let withLocalSome := boolText svc1.handlerWithLocal.isSome
    let (acc1, drained1, out1) ← driveService sink1 entry svc1 "main"
    let observed ← getObs bodyCell
    let published ← getObs pubCell

    let sink2 ← Sink.new
    let bodyCellDirect ← Std.Mutex.new (none : Option String)
    let pubCellDirect ← Std.Mutex.new (none : Option String)
    let directHandler : LeanIn.Async.Service.HandlerWithLocal String String :=
      { runWithLocal := fun loc push acc done =>
          lp12Machine.runWithAbort () loc push bodyCellDirect acc.payload.payload done
            LeanIn.Async.AbortDestination.unscoped }
    let svc2 ← LeanIn.Async.Service.newWithLocal directHandler (publishLocal pubCellDirect) onFault
      (Sink.push sink2) 4
    let (acc2, drained2, out2) ← driveService sink2 entry svc2 "direct"
    let directObserved ← getObs bodyCellDirect
    let directPublished ← getObs pubCellDirect

    let sink3 ← Sink.new
    let legacyBody ← Std.Mutex.new (none : Option String)
    let legacyPubCell ← Std.Mutex.new (none : Option String)
    let handler3 : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.machine (fun push acc done =>
        lp12Machine.run () push legacyBody acc.payload.payload done)
    let svc3 ← LeanIn.Async.Service.new handler3 (publishLocal legacyPubCell) onFault
      (Sink.push sink3) 4
    let (acc3, drained3, out3) ← driveService sink3 empty svc3 "legacy"
    let legacyMachine ← getObs legacyBody
    let legacyPublished ← getObs legacyPubCell

    let sink4 ← Sink.new
    let ioPubCell ← Std.Mutex.new (none : Option String)
    let handler4 : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.io (fun _acc => pure "ok")
    let svc4 ← LeanIn.Async.Service.new handler4 (publishTagged ioPubCell) onFault
      (Sink.push sink4) 4
    let (acc4, drained4, out4) ← driveService sink4 empty svc4 "io"
    let ioPublished ← getObs ioPubCell

    let sink5 ← Sink.new
    let defaultPubCell ← Std.Mutex.new (none : Option String)
    let handler5 : LeanIn.Async.Service.Handler String String :=
      LeanIn.Async.Service.Handler.io (fun _acc => pure "ok")
    let svc5 ← LeanIn.Async.Service.new handler5 (publishLocal defaultPubCell) onFault
      (Sink.push sink5) 4
    let defaultNone := boolText svc5.handlerWithLocal.isNone
    let (acc5, drained5, out5) ← driveService sink5 empty svc5 "default"
    let defaultPublished ← getObs defaultPubCell

    let sink6 ← Sink.new
    let braceCell ← Std.Mutex.new (none : Option String)
    let handler6 : LeanIn.Async.Service.Handler String String :=
      { run := fun _push _acc done => done.done "ok" }
    let svc6 ← LeanIn.Async.Service.new handler6 (publishFolded braceCell) onFault
      (Sink.push sink6) 4
    let (acc6, drained6, out6) ← driveService sink6 empty svc6 "brace"
    let braceForm ← getObs braceCell

    let sink7 ← Sink.new
    let angleCell ← Std.Mutex.new (none : Option String)
    let handler7 : LeanIn.Async.Service.Handler String String :=
      ⟨fun _push _acc done => done.done "ok"⟩
    let svc7 ← LeanIn.Async.Service.new handler7 (publishFolded angleCell) onFault
      (Sink.push sink7) 4
    let (acc7, drained7, out7) ← driveService sink7 empty svc7 "angle"
    let angleForm ← getObs angleCell

    let okCase (a : String) (d : Bool) (o : Nat) : Bool :=
      a == "accepted" && d && o == 0
    let lifecycle :=
      if okCase acc1 drained1 out1 && okCase acc2 drained2 out2 &&
          okCase acc3 drained3 out3 && okCase acc4 drained4 out4 &&
          okCase acc5 drained5 out5 && okCase acc6 drained6 out6 &&
          okCase acc7 drained7 out7 then "ok" else "bad"
    let fs ← faults.atomically do get
    let faultText := if fs.isEmpty then "none" else String.intercalate "," fs
    emit "LP12" [("entry", localTag entry), ("observed", observed),
      ("published", published), ("directObserved", directObserved),
      ("directPublished", directPublished), ("defaultNone", defaultNone),
      ("withLocalSome", withLocalSome), ("legacyMachine", legacyMachine),
      ("legacyPublished", legacyPublished),
      ("ioPublished", ioPublished), ("defaultPublished", defaultPublished),
      ("braceForm", braceForm), ("angleForm", angleForm), ("lifecycle", lifecycle),
      ("faults", faultText)]
    return 0
  catch e =>
    IO.eprintln s!"LP12: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP12

-- @row LP13
private structure LP13Obs where
  defaultTag : String
  scopedTag : String
  afterTag : String
  ctxScopedTag : String
  ctxAfterTag : String

private def LP13Obs.sentinel (tag : String) : LP13Obs :=
  { defaultTag := tag, scopedTag := tag, afterTag := tag, ctxScopedTag := tag, ctxAfterTag := tag }

private def lp13Body : Runtime.Pinned LP13Obs := do
  let defaultLocal ← Runtime.Pinned.«local»
  let scopedPinned : Runtime.Pinned (String × String) := do
    let l ← Runtime.Pinned.«local»
    let t ← Runtime.Pinned.awaitTask
      (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
    return (localTag l, localTag t)
  let (scopedTag, ctxScopedTag) ← Runtime.Pinned.withLocal entryLocal scopedPinned
  let afterTag ← Runtime.Pinned.«local»
  let ctxAfterTag ← Runtime.Pinned.awaitTask
    (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
  return LP13Obs.mk (localTag defaultLocal) scopedTag (localTag afterTag) ctxScopedTag (localTag ctxAfterTag)

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    let obsCell ← Std.Mutex.new (none : Option LP13Obs)
    let empty : LeanIn.Task.Local := {}
    let caller : LeanIn.Task.Async Unit := do
      let started ← LeanIn.Task.Async.withLocal empty
        (Runtime.Pinned.startOn e 0 lp13Body)
      match started with
      | .error _ =>
          LeanIn.Task.Async.ofIO do
            obsCell.atomically do set (some (LP13Obs.sentinel "refused"))
      | .ok h =>
          let s ← Runtime.PinnedEntry.await h
          match s with
          | .completed o =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some o)
          | _ =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some (LP13Obs.sentinel "failed"))
    spawnBodyWait e 0 caller
    let obs := match ← obsCell.atomically do pure (← get) with
      | some o => o
      | none => LP13Obs.sentinel "none"
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    let settlement :=
      if obs.defaultTag == "none" || obs.defaultTag == "refused" ||
          obs.defaultTag == "failed" then "incomplete" else "completed"
    emit "LP13" [("entry", localTag empty), ("defaultLocal", obs.defaultTag),
      ("scoped", obs.scopedTag), ("after", obs.afterTag), ("ctxScoped", obs.ctxScopedTag),
      ("ctxAfter", obs.ctxAfterTag), ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP13: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP13

-- @row LP14
private def lp14Body : Runtime.Pinned LeanIn.Task.Local :=
  Runtime.Pinned.«local»

private def lp14StartAndRead {cap : Nat} (e : Runtime.Executor cap) (useStart : Bool)
    (firing : LeanIn.Task.Local) : LeanIn.Task.Async String := do
  let started ← LeanIn.Task.Async.withLocal firing
    (if useStart then Runtime.Pinned.start e lp14Body
     else Runtime.Pinned.startOn e 0 lp14Body)
  match started with
  | .error _ => return "refused"
  | .ok h =>
      let s ← Runtime.PinnedEntry.await h
      match s with
      | .completed l => return localTag l
      | _ => return "incomplete"

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    let obsCell ← Std.Mutex.new (none : Option (String × String × String))
    let caller : LeanIn.Task.Async Unit := do
      let current ← lp14StartAndRead e true entryLocal
      let explicit ← lp14StartAndRead e false entryLocal
      let emptyControl ← lp14StartAndRead e false ({} : LeanIn.Task.Local)
      LeanIn.Task.Async.ofIO do
        obsCell.atomically do set (some (current, explicit, emptyControl))
    spawnBodyWait e 0 caller
    let (currentSeeded, explicitSeeded, emptyControl) :=
      match ← obsCell.atomically do pure (← get) with
      | some obs => obs
      | none => ("none", "none", "none")
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    let isTag (s : String) : Bool := s != "refused" && s != "incomplete" && s != "none"
    let settlement :=
      if isTag currentSeeded && isTag explicitSeeded && isTag emptyControl then "completed"
      else "incomplete"
    emit "LP14" [("entry", localTag entryLocal), ("currentSeeded", currentSeeded),
      ("explicitSeeded", explicitSeeded), ("emptyControl", emptyControl),
      ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP14: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP14

-- @row LP15
private structure LP15InnerObs where
  outer : LeanIn.Task.Local
  inner : LeanIn.Task.Local
  bindInner : LeanIn.Task.Local
  afterBind : LeanIn.Task.Local
  afterRet : LeanIn.Task.Local
  handler : LeanIn.Task.Local
  afterError : LeanIn.Task.Local

private def lp15InnerBlock : Runtime.Pinned LP15InnerObs := do
  let outer ← Runtime.Pinned.«local»
  let inner ← Runtime.Pinned.withLocal childSpan Runtime.Pinned.«local»
  let (bindInner, afterBind) ← Runtime.Pinned.bind
    (Runtime.Pinned.withLocal childSpan Runtime.Pinned.«local»)
    (fun v => do
      let after ← Runtime.Pinned.«local»
      return (v, after))
  let _ ← Runtime.Pinned.withLocal childSpan (Runtime.Pinned.ret ())
  let afterRet ← Runtime.Pinned.«local»
  let handler ← Runtime.Pinned.handle
    (Runtime.Pinned.withLocal childSpan
      (Runtime.Pinned.fail (α := LeanIn.Task.Local) (IO.userError "lp15-boom")))
    (fun _ => Runtime.Pinned.«local»)
  let afterError ← Runtime.Pinned.«local»
  return LP15InnerObs.mk outer inner bindInner afterBind afterRet handler afterError

private structure LP15Obs where
  atEntry : String
  outer : String
  inner : String
  bindInner : String
  afterBind : String
  afterRet : String
  handler : String
  afterError : String
  afterOuter : String

private def LP15Obs.sentinel (tag : String) : LP15Obs :=
  { atEntry := tag, outer := tag, inner := tag, bindInner := tag,
    afterBind := tag, afterRet := tag, handler := tag, afterError := tag, afterOuter := tag }

private def lp15Body : Runtime.Pinned LP15Obs := do
  let atEntry ← Runtime.Pinned.«local»
  let innerObs ← Runtime.Pinned.withLocal entryLocal lp15InnerBlock
  let afterOuter ← Runtime.Pinned.«local»
  return LP15Obs.mk (localTag atEntry) (localTag innerObs.outer) (localTag innerObs.inner)
    (localTag innerObs.bindInner) (localTag innerObs.afterBind) (localTag innerObs.afterRet)
    (localTag innerObs.handler) (localTag innerObs.afterError) (localTag afterOuter)

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    let obsCell ← Std.Mutex.new (none : Option LP15Obs)
    let empty : LeanIn.Task.Local := {}
    let caller : LeanIn.Task.Async Unit := do
      let started ← LeanIn.Task.Async.withLocal empty
        (Runtime.Pinned.startOn e 0 lp15Body)
      match started with
      | .error _ =>
          LeanIn.Task.Async.ofIO do
            obsCell.atomically do set (some (LP15Obs.sentinel "refused"))
      | .ok h =>
          let s ← Runtime.PinnedEntry.await h
          match s with
          | .completed o =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some o)
          | _ =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some (LP15Obs.sentinel "failed"))
    spawnBodyWait e 0 caller
    let obs := match ← obsCell.atomically do pure (← get) with
      | some o => o
      | none => LP15Obs.sentinel "none"
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    let settlement :=
      if obs.atEntry == "none" || obs.atEntry == "refused" ||
          obs.atEntry == "failed" then "incomplete" else "completed"
    emit "LP15" [("entry", localTag empty), ("atEntry", obs.atEntry),
      ("outer", obs.outer), ("inner", obs.inner), ("bindInner", obs.bindInner),
      ("afterBind", obs.afterBind), ("afterRet", obs.afterRet),
      ("handler", obs.handler), ("afterError", obs.afterError),
      ("afterOuter", obs.afterOuter), ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP15: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP15


-- @row LP16
private structure LP16Inner where
  spawnPinned : String
  spawnCtx : String
  awaitSharedPinned : String
  awaitSharedCtx : String
  afterSharedPinned : String
  afterSharedCtx : String
  cancelStatus : String
  cancelledPinned : String
  cancelledCtx : String

private structure LP16Obs where
  entry : String
  spawnPinned : String
  spawnCtx : String
  awaitSharedPinned : String
  awaitSharedCtx : String
  afterSharedPinned : String
  afterSharedCtx : String
  cancelStatus : String
  cancelledPinned : String
  cancelledCtx : String
  afterScope : String

private def LP16Obs.sentinel (tag : String) : LP16Obs :=
  { entry := tag, spawnPinned := tag, spawnCtx := tag, awaitSharedPinned := tag,
    awaitSharedCtx := tag, afterSharedPinned := tag, afterSharedCtx := tag,
    cancelStatus := tag, cancelledPinned := tag, cancelledCtx := tag, afterScope := tag }

private def lp16Child : Runtime.Pinned (String × String) := do
  let p ← Runtime.Pinned.«local»
  let c ← Runtime.Pinned.awaitTask
    (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
  return (localTag p, localTag c)

private def lp16Inner : Runtime.Pinned LP16Inner := do
  let cancelCell ← Runtime.Pinned.liftIO (Std.Mutex.new (none : Option (String × String)))
  let child ← Runtime.Pinned.spawn lp16Child
  let spawnResult ← Runtime.Pinned.await child
  let (spawnPinned, spawnCtx) := spawnResult
  let child2 ← Runtime.Pinned.spawn lp16Child
  let sharedResult ← Runtime.Pinned.awaitShared (Runtime.Pinned.detach child2)
  let (awaitSharedPinned, awaitSharedCtx) := sharedResult
  let afterSharedPinned ← Runtime.Pinned.«local»
  let afterSharedCtx ← Runtime.Pinned.awaitTask
    (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
  let pending ← Runtime.Pinned.spawn
    (Runtime.Pinned.awaitTask (⟨fun _ _ => pure ()⟩ : LeanIn.Task.Async Unit))
  let cancelUnit ← Runtime.Pinned.awaitShared
    (Runtime.Pinned.cancelShared pending (IO.userError "lp16-cancel"))
  let cancelStatus := match cancelUnit with
    | () => "ok"
  let _ ← Runtime.Pinned.handle (Runtime.Pinned.await pending)
    (fun _ => do
      let p ← Runtime.Pinned.«local»
      let c ← Runtime.Pinned.awaitTask
        (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
      Runtime.Pinned.liftIO do
        cancelCell.atomically do set (some (localTag p, localTag c)))
  let cancelResult ← Runtime.Pinned.liftIO (cancelCell.atomically do pure (← get))
  let (cancelledPinned, cancelledCtx) := match cancelResult with
    | some pair => pair
    | none => ("none", "none")
  return LP16Inner.mk spawnPinned spawnCtx awaitSharedPinned
    awaitSharedCtx (localTag afterSharedPinned) (localTag afterSharedCtx)
    cancelStatus cancelledPinned cancelledCtx

private def lp16Body : Runtime.Pinned LP16Obs := do
  let entry ← Runtime.Pinned.«local»
  let inner ← Runtime.Pinned.withLocal entryLocal lp16Inner
  let afterScope ← Runtime.Pinned.«local»
  return LP16Obs.mk (localTag entry) inner.spawnPinned inner.spawnCtx
    inner.awaitSharedPinned inner.awaitSharedCtx inner.afterSharedPinned inner.afterSharedCtx
    inner.cancelStatus inner.cancelledPinned inner.cancelledCtx (localTag afterScope)

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    let obsCell ← Std.Mutex.new (none : Option LP16Obs)
    let empty : LeanIn.Task.Local := {}
    let caller : LeanIn.Task.Async Unit := do
      let started ← LeanIn.Task.Async.withLocal empty
        (Runtime.Pinned.startOn e 0 lp16Body)
      match started with
      | .error _ =>
          LeanIn.Task.Async.ofIO do
            obsCell.atomically do set (some (LP16Obs.sentinel "refused"))
      | .ok h =>
          let s ← Runtime.PinnedEntry.await h
          match s with
          | .completed o =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some o)
          | _ =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some (LP16Obs.sentinel "failed"))
    spawnBodyWait e 0 caller
    let obs := match ← obsCell.atomically do pure (← get) with
      | some o => o
      | none => LP16Obs.sentinel "none"
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    let settlement :=
      if obs.entry == "none" || obs.entry == "refused" ||
          obs.entry == "failed" then "incomplete" else "completed"
    emit "LP16" [("entry", obs.entry), ("spawnPinned", obs.spawnPinned),
      ("spawnCtx", obs.spawnCtx), ("awaitSharedPinned", obs.awaitSharedPinned),
      ("awaitSharedCtx", obs.awaitSharedCtx), ("afterSharedPinned", obs.afterSharedPinned),
      ("afterSharedCtx", obs.afterSharedCtx), ("cancelStatus", obs.cancelStatus),
      ("cancelledPinned", obs.cancelledPinned), ("cancelledCtx", obs.cancelledCtx),
      ("afterScope", obs.afterScope), ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP16: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP16

-- @row LP17
private def lp17PinnedIO {α : Type} (act : IO α) : Runtime.Pinned α :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)))

private def lp17PinnedDerivedLocal : Runtime.Pinned LeanIn.Task.Local :=
  Runtime.Pinned.awaitShared (Runtime.Shared.ofEAsync
    (LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.«local»))

private def lp17Setter (obsCell : Std.Mutex (List (String × String)))
    (pairs : List (String × String)) : Runtime.Pinned Unit :=
  lp17PinnedIO do
    obsCell.atomically do modify fun xs => xs ++ pairs

private def lp17PlaceBody : LeanIn.Task.EAsync IO.Error String := do
  let l ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.«local»
  return localTag l

private def lp17Handler (obsCell : Std.Mutex (List (String × String))) :
    Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let connEntry ← Runtime.Pinned.«local»
  let _ ← lp17Setter obsCell [("connEntry", localTag connEntry)]
  let _ ← Runtime.Pinned.withLocal entryLocal (do
    let awaitTaskPinned ← Runtime.Pinned.«local»
    let awaitTaskCtx ← Runtime.Pinned.awaitTask
      (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
    let finBody ← Runtime.Pinned.finally
      (do
        let p ← Runtime.Pinned.«local»
        let c ← Runtime.Pinned.awaitTask
          (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
        pure (localTag p, localTag c))
      (do
        let p ← Runtime.Pinned.«local»
        let c ← Runtime.Pinned.awaitTask
          (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
        lp17Setter obsCell [("finallyFinPinned", localTag p),
          ("finallyFinCtx", localTag c)])
    let placed ← Runtime.Pinned.placeOn 0 .strict lp17PlaceBody
    let placeBody := match placed with
      | .ok tag => tag
      | .error err => "error:" ++ errText err
    let leafResult ← Runtime.PinnedConn.awaitLeaf (α := String) pc
      (fun resume => resume (.value "leaf"))
    let leafValue := match leafResult with
      | .value v => v
      | .error err => "error:" ++ errText err
      | .abort err => "abort:" ++ errText err
    let leafPinned ← Runtime.Pinned.«local»
    let leafCtx ← Runtime.Pinned.awaitTask
      (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
    let _ ← lp17Setter obsCell [
      ("awaitTaskPinned", localTag awaitTaskPinned), ("awaitTaskCtx", localTag awaitTaskCtx),
      ("finallyBodyPinned", finBody.1), ("finallyBodyCtx", finBody.2),
      ("placeBody", placeBody), ("leafValue", leafValue),
      ("leafPinned", localTag leafPinned), ("leafCtx", localTag leafCtx)]
    let _ ← Runtime.PinnedConn.close pc
    let recvPinned ← Runtime.Pinned.«local»
    let recvCtx ← lp17PinnedDerivedLocal
    lp17Setter obsCell [
      ("recvPinned", localTag recvPinned), ("recvCtx", localTag recvCtx)])
  let afterScopePinned ← Runtime.Pinned.«local»
  let afterScopeCtx ← lp17PinnedDerivedLocal
  lp17Setter obsCell [
    ("afterScopePinned", localTag afterScopePinned),
    ("afterScopeCtx", localTag afterScopeCtx)]

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let obsCell ← Std.Mutex.new ([] : List (String × String))
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let addrText := match addr with
        | .v4 a => s!"127.0.0.1:{a.port}"
        | .v6 _ => "127.0.0.1:0"
      say s!"lp|ready={addrText}"
    let handler := lp17Handler obsCell
    let _ ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler
    let fields ← obsCell.atomically do pure (← get)
    let lookup (key : String) (fallback : String) : String :=
      match fields.find? (fun (k, _) => k == key) with
      | some (_, v) => v
      | none => fallback
    let connEntry := lookup "connEntry" "none"
    let settlement :=
      if connEntry == "none" then "incomplete" else "completed"
    emit "LP17" [("entry", localTag entryLocal), ("connEntry", connEntry),
      ("awaitTaskPinned", lookup "awaitTaskPinned" "none"),
      ("awaitTaskCtx", lookup "awaitTaskCtx" "none"),
      ("finallyBodyPinned", lookup "finallyBodyPinned" "none"),
      ("finallyBodyCtx", lookup "finallyBodyCtx" "none"),
      ("finallyFinPinned", lookup "finallyFinPinned" "none"),
      ("finallyFinCtx", lookup "finallyFinCtx" "none"),
      ("placeBody", lookup "placeBody" "none"),
      ("leafValue", lookup "leafValue" "none"),
      ("leafPinned", lookup "leafPinned" "none"),
      ("leafCtx", lookup "leafCtx" "none"),
      ("recvPinned", lookup "recvPinned" "none"),
      ("recvCtx", lookup "recvCtx" "none"),
      ("afterScopePinned", lookup "afterScopePinned" "none"),
      ("afterScopeCtx", lookup "afterScopeCtx" "none"),
      ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP17: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP17

-- @row LP18
private def lp18LocalA : LeanIn.Task.Local := { requestId := 22, trace := "lp-A" }
private def lp18LocalB : LeanIn.Task.Local := { requestId := 44, trace := "lp-B" }

private def lp18ReadBoth : Runtime.Pinned (String × String) := do
  let p ← Runtime.Pinned.«local»
  let c ← Runtime.Pinned.awaitTask
    (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
  return (localTag p, localTag c)

private structure LP18Obs where
  entry : String
  connEntry : String
  requestAPinned : String
  requestACtx : String
  between : String
  requestBPinned : String
  requestBCtx : String
  connAfter : String
  ctxAfter : String

private def LP18Obs.sentinel (tag : String) : LP18Obs :=
  { entry := tag, connEntry := tag, requestAPinned := tag, requestACtx := tag,
    between := tag, requestBPinned := tag, requestBCtx := tag,
    connAfter := tag, ctxAfter := tag }

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let obsCell ← Std.Mutex.new (none : Option LP18Obs)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let addrText := match addr with
        | .v4 a => s!"127.0.0.1:{a.port}"
        | .v6 _ => "127.0.0.1:0"
      say s!"lp|ready={addrText}"
    let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let connEntry ← Runtime.Pinned.«local»
      let (requestAPinned, requestACtx) ← Runtime.Pinned.withLocal lp18LocalA lp18ReadBoth
      let between ← Runtime.Pinned.«local»
      let (requestBPinned, requestBCtx) ← Runtime.Pinned.withLocal lp18LocalB lp18ReadBoth
      let connAfter ← Runtime.Pinned.«local»
      let ctxAfter ← Runtime.Pinned.awaitTask
        (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
      let _ ← Runtime.PinnedConn.liftIO do
        obsCell.atomically do
          set (some (LP18Obs.mk (localTag ({} : LeanIn.Task.Local)) (localTag connEntry)
            requestAPinned requestACtx (localTag between) requestBPinned requestBCtx
            (localTag connAfter) (localTag ctxAfter)))
      pure ()
    let _ ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler
    let obs := match ← obsCell.atomically do pure (← get) with
      | some o => o
      | none => LP18Obs.sentinel "none"
    let settlement :=
      if obs.connEntry == "none" then "incomplete" else "completed"
    emit "LP18" [("entry", localTag ({} : LeanIn.Task.Local)), ("connEntry", obs.connEntry),
      ("requestAPinned", obs.requestAPinned), ("requestACtx", obs.requestACtx),
      ("between", obs.between), ("requestBPinned", obs.requestBPinned),
      ("requestBCtx", obs.requestBCtx), ("connAfter", obs.connAfter),
      ("ctxAfter", obs.ctxAfter), ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP18: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP18

-- @row LP19
private async def lp19Machine (c : LeanIn.Runtime.PinnedConn)
    (push : LeanIn.Task.Item → BaseIO Unit) (finSeen : Std.Mutex (List String)) :
    LeanIn.Task.Local := do
  finally do
    let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
    (do finSeen.atomically do modify fun xs => xs ++ ["fin:" ++ localTag l])
    return ()
  let l : LeanIn.Task.Local := await (LeanIn.Async.awaitOp push LeanIn.Task.Async.«local»)
  return l

private structure LP19Obs where
  entry : String
  body : String
  fin : String
  controlBody : String
  controlFin : String

private def LP19Obs.sentinel (tag : String) : LP19Obs :=
  { entry := tag, body := tag, fin := tag, controlBody := tag, controlFin := tag }

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hooks ← Runtime.Hooks.new
    let push := Runtime.sharedPush e
    let obsCell ← Std.Mutex.new (none : Option LP19Obs)
    let finScoped ← Std.Mutex.new ([] : List String)
    let finControl ← Std.Mutex.new ([] : List String)
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      let addrText := match addr with
        | .v4 a => s!"127.0.0.1:{a.port}"
        | .v6 _ => "127.0.0.1:0"
      say s!"lp|ready={addrText}"
    let handler : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
      let route := Runtime.PinnedConn.route pc
      let scopedResult ← Runtime.Pinned.withLocal entryLocal
        (route.run (fun pc' => lp19Machine pc' push finScoped))
      let body := match scopedResult with
        | .ok l => localTag l
        | .error err => "error:" ++ errText err
      let finScopedXs ← Runtime.PinnedConn.liftIO (finScoped.atomically do get)
      let control ← route.run (fun pc' => lp19Machine pc' push finControl)
      let controlBody := match control with
        | .ok l => localTag l
        | .error err => "error:" ++ errText err
      let finControlXs ← Runtime.PinnedConn.liftIO (finControl.atomically do get)
      let _ ← Runtime.PinnedConn.liftIO do
        obsCell.atomically do
          set (some (LP19Obs.mk (localTag entryLocal) body
            (String.intercalate "," finScopedXs) controlBody
            (String.intercalate "," finControlXs)))
      pure ()
    let _ ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce handler
    let obs := match ← obsCell.atomically do pure (← get) with
      | some o => o
      | none => LP19Obs.sentinel "none"
    let settlement :=
      if obs.body == "none" then "incomplete" else "completed"
    emit "LP19" [("entry", localTag entryLocal), ("body", obs.body), ("fin", obs.fin),
      ("controlBody", obs.controlBody), ("controlFin", obs.controlFin),
      ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP19: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP19

-- @row LP20
private def lp20Wrapper : LeanIn.Task.EAsync IO.Error String :=
  LeanIn.Task.EAsync.ofAsync do
    let l ← LeanIn.Task.Async.«local»
    return localTag l

private def lp20Render : Except IO.Error String → String
  | .ok tag => "ok:" ++ tag
  | .error err => "error:" ++ errText err

private structure LP20Obs where
  entry : String
  scopedValue : String
  afterScopedPinned : String
  afterScopedCtx : String
  outside : String

private def LP20Obs.sentinel (tag : String) : LP20Obs :=
  { entry := tag, scopedValue := tag, afterScopedPinned := tag,
    afterScopedCtx := tag, outside := tag }

private def lp20Body : Runtime.Pinned LP20Obs := do
  let entry ← Runtime.Pinned.«local»
  let (scopedValue, afterScopedPinned, afterScopedCtx) ←
    Runtime.Pinned.withLocal entryLocal (do
      let scopedResult ← Runtime.Pinned.awaitTask lp20Wrapper
      let afterScopedPinned ← Runtime.Pinned.«local»
      let afterScopedCtx ← Runtime.Pinned.awaitTask
        (LeanIn.Task.Async.«local» : LeanIn.Task.Async LeanIn.Task.Local)
      return (lp20Render scopedResult, localTag afterScopedPinned, localTag afterScopedCtx))
  let outside ← Runtime.Pinned.awaitTask lp20Wrapper
  return LP20Obs.mk (localTag entry) scopedValue afterScopedPinned afterScopedCtx
    (lp20Render outside)

public def main : IO UInt32 := do
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let c ← Runtime.startCarriers e 1
    waitOwnerTid c 0
    let obsCell ← Std.Mutex.new (none : Option LP20Obs)
    let empty : LeanIn.Task.Local := {}
    let caller : LeanIn.Task.Async Unit := do
      let started ← LeanIn.Task.Async.withLocal empty
        (Runtime.Pinned.startOn e 0 lp20Body)
      match started with
      | .error _ =>
          LeanIn.Task.Async.ofIO do
            obsCell.atomically do set (some (LP20Obs.sentinel "refused"))
      | .ok h =>
          let s ← Runtime.PinnedEntry.await h
          match s with
          | .completed o =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some o)
          | _ =>
              LeanIn.Task.Async.ofIO do
                obsCell.atomically do set (some (LP20Obs.sentinel "failed"))
    spawnBodyWait e 0 caller
    let obs := match ← obsCell.atomically do pure (← get) with
      | some o => o
      | none => LP20Obs.sentinel "none"
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    let settlement :=
      if obs.entry == "none" || obs.entry == "refused" ||
          obs.entry == "failed" then "incomplete" else "completed"
    emit "LP20" [("entry", obs.entry), ("scoped", obs.scopedValue),
      ("afterScopedPinned", obs.afterScopedPinned), ("afterScopedCtx", obs.afterScopedCtx),
      ("outside", obs.outside), ("settlement", settlement)]
    return 0
  catch e =>
    IO.eprintln s!"LP20: SETUP ERROR: {errText e}"
    return 2
-- @row-end LP20


