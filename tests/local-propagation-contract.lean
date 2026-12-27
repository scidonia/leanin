module

import LeanIn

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


