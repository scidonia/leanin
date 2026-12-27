module

import LeanIn

/-!
# Task lifecycle counters contract driver

Standalone linked driver for `tests/task-lifecycle-counters-contract.md`. It is compiled from stdin by
`tests/task-lifecycle-counters-contract.sh` against the built tree, linked into a temporary directory, and prints
one `tlc<n>|...` record line per observation. TLC6 is a pure text and pin detector in the shell and does not
invoke this driver.
-/

open LeanIn

namespace TaskLifecycleCountersContract

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def boolText (b : Bool) : String := if b then "true" else "false"

private def countersText (o : Option LeanIn.Sched.TaskLifecycleCounters) : String :=
  match o with
  | none => "none"
  | some c => s!"some:{c.spawn}:{c.firstFire}:{c.settle}"

private def emitCounters (caseId phase source : String)
    (o : Option LeanIn.Sched.TaskLifecycleCounters) : IO Unit := do
  match o with
  | some c =>
      say s!"{caseId}|counters|phase={phase}|source={source}|present=some|spawn={c.spawn}|firstFire={c.firstFire}|settle={c.settle}"
  | none =>
      say s!"{caseId}|counters|phase={phase}|source={source}|present=none|spawn=none|firstFire=none|settle=none"

private def emitExecutorCounters (caseId phase : String) (e : Runtime.Executor 256) : IO Unit := do
  let o ← LeanIn.Sched.Executor.lifecycleCounters e
  emitCounters caseId phase "executor" o

private def emitHandleCounters (caseId phase : String)
    (h : Runtime.Handle LeanIn.Task.Item 256) : IO Unit := do
  let m ← Runtime.Handle.metrics h
  emitCounters caseId phase "handle" m.lifecycle

private def emitExecutorMetrics (caseId phase : String) (e : Runtime.Executor 256) : IO Unit := do
  let ms ← LeanIn.Sched.Executor.metrics e
  match ms with
  | none =>
      say s!"{caseId}|metrics|phase={phase}|source=executor|carriers=none|len=0|tid=none|fired=none|busyNanos=none"
  | some rows =>
      match rows with
      | [] =>
          say s!"{caseId}|metrics|phase={phase}|source=executor|carriers=some|len=0|tid=none|fired=none|busyNanos=none"
      | c :: _ =>
          say s!"{caseId}|metrics|phase={phase}|source=executor|carriers=some|len={rows.length}|tid={c.tid.toNat}|fired={c.fired}|busyNanos={c.busyNanos}"

private def emitHandleMetrics (caseId phase : String)
    (h : Runtime.Handle LeanIn.Task.Item 256) : IO Unit := do
  let m ← Runtime.Handle.metrics h
  let (tag, len, tid, fired, busy) :=
    match m.carriers with
    | none => ("none", 0, "none", "none", "none")
    | some rows =>
        match rows with
        | [] => ("some", 0, "none", "none", "none")
        | c :: _ =>
            ("some", rows.length, toString c.tid.toNat, toString c.fired, toString c.busyNanos)
  say s!"{caseId}|metrics|phase={phase}|source=handle|carriers={tag}|len={len}|tid={tid}|fired={fired}|busyNanos={busy}|lifecycle={countersText m.lifecycle}"

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

private def resolveJoin {α : Type} (j : LeanIn.Task.Join α) (v : α)
    (push : LeanIn.Task.Item → BaseIO Unit) : LeanIn.Task.Async Unit :=
  LeanIn.Task.Async.ofIO (do
    let _ ← LeanIn.Task.Join.resolveFirst? j push v
    pure ())

private def placementRefusalName : Runtime.WorkerPlacementRefusal → String
  | .invalidWorker => "error:invalidWorker"
  | .foreignWorker => "error:foreignWorker"
  | .stoppedLane => "error:stoppedLane"

private def placementText {α : Type}
    (r : Except Runtime.WorkerPlacementRefusal α) : String :=
  match r with
  | .ok _ => "ok"
  | .error e => placementRefusalName e

private def refusalName : Runtime.PinnedEntryRefusal → String
  | .noIdentity => "noIdentity"
  | .wrongExecutor => "wrongExecutor"
  | .unregisteredThread => "unregisteredThread"
  | .stoppedLane => "stoppedLane"

private def settlementText {α : Type} : Runtime.PinnedEntrySettlement α → String
  | .completed _ => "completed"
  | .failed _ => "failed"
  | .cancelled _ => "cancelled"
  | .laneStopped => "laneStopped"

private def emitErrorTag (caseId kind : String) (action : IO α) : IO Unit := do
  try
    let _ ← action
    say s!"{caseId}|error|kind={kind}|outcome=returned"
  catch _ =>
    say s!"{caseId}|error|kind={kind}|outcome=refused"

private def runTLC1 : IO UInt32 := do
  let e : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let h := Runtime.handle e
  emitExecutorCounters "tlc1" "initial" e
  emitHandleCounters "tlc1" "initial" h
  emitHandleMetrics "tlc1" "initial" h
  emitExecutorMetrics "tlc1" "initial" e
  let started ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let push := Runtime.sharedPush e
  let childBody : LeanIn.Task.Async Unit := do
    resolveJoin started () push
    awaitJoin release
  let prog : LeanIn.Task.Async Unit := do
    let child ← LeanIn.Task.Async.spawn childBody
    awaitJoin started
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc1" "mid" e)
    LeanIn.Task.Async.ofIO (emitHandleCounters "tlc1" "mid" h)
    LeanIn.Task.Async.ofIO (emitHandleMetrics "tlc1" "mid" h)
    resolveJoin release () push
    let _ ← LeanIn.Task.Async.await child
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc1" "postChild" e)
    LeanIn.Task.Async.ofIO (emitHandleCounters "tlc1" "postChild" h)
    LeanIn.Task.Async.ofIO (emitHandleMetrics "tlc1" "postChild" h)
    LeanIn.Task.Async.ofIO (emitExecutorMetrics "tlc1" "postChild" e)
    pure ()
  let _ ← Runtime.run e prog
  emitExecutorCounters "tlc1" "after" e
  emitHandleCounters "tlc1" "after" h
  emitHandleMetrics "tlc1" "after" h
  emitExecutorMetrics "tlc1" "after" e
  return 0

private def runTLC2 : IO UInt32 := do
  let e : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let h := Runtime.handle e
  emitExecutorCounters "tlc2" "initial" e
  let push := Runtime.sharedPush e
  let srStarted ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let srEntered ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let srRelease ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let bodyStarted ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let bodyGate ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let finStarted ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let finRelease ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let dStarted ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let dRelease ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let dCleanupStarted ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let dCompleteCell ← Std.Mutex.new (none : Option (Except IO.Error Unit → IO Unit))
  let prog : LeanIn.Task.Async Unit := do
    let srBody : LeanIn.Task.Async Nat := do
      resolveJoin srStarted () push
      pure 7
    let srReady : Nat → LeanIn.Task.Async Unit := fun _ => do
      resolveJoin srEntered () push
      awaitJoin srRelease
    let srChild ← LeanIn.Task.Async.spawnRoot srBody srReady
    awaitJoin srStarted
    awaitJoin srEntered
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "spawnRootMid" e)
    resolveJoin srRelease () push
    let srValue ← LeanIn.Task.Async.await srChild
    LeanIn.Task.Async.ofIO (say s!"tlc2|value|phase=spawnRoot|value={srValue}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "afterSpawnRoot" e)
    LeanIn.Task.Async.ofIO (emitHandleCounters "tlc2" "afterSpawnRoot" h)
    LeanIn.Task.Async.ofIO (emitHandleMetrics "tlc2" "afterSpawnRoot" h)
    let childBody : LeanIn.Task.Async Unit := do
      resolveJoin bodyStarted () push
      awaitJoin bodyGate
    let fin : LeanIn.Task.Async Unit := do
      resolveJoin finStarted () push
      awaitJoin finRelease
    let dchild ← LeanIn.Task.Async.spawn (LeanIn.Task.Async.«finally» childBody fin)
    awaitJoin bodyStarted
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "beforeCancel" e)
    LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel dchild push ())
    awaitJoin finStarted
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "cleanupPending" e)
    resolveJoin finRelease () push
    let _ ← LeanIn.Task.Async.await dchild
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "afterCancel" e)
    LeanIn.Task.Async.ofIO (emitHandleCounters "tlc2" "afterCancel" h)
    LeanIn.Task.Async.ofIO (emitHandleMetrics "tlc2" "afterCancel" h)
    let dBody := do
      resolveJoin dStarted () push
      awaitJoin dRelease
    let defChild ← LeanIn.Task.Async.spawn dBody
    awaitJoin dStarted
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "deferredStarted" e)
    let start : (Except IO.Error Unit → IO Unit) → IO Unit := fun complete => do
      dCompleteCell.atomically do set (some complete)
      let _ ← LeanIn.Task.Join.resolveFirst? dCleanupStarted push ()
      pure ()
    let id? ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.registerCleanup defChild.token start)
    match id? with
    | none =>
        LeanIn.Task.Async.ofIO (say "tlc2|deferred|phase=cleanup|registered=false|begun=false")
    | some id =>
        let begun? ← LeanIn.Task.Async.ofIO
          (LeanIn.Task.Cancel.beginOrdinaryCleanup defChild.token id push)
        LeanIn.Task.Async.ofIO
          (say s!"tlc2|deferred|phase=cleanup|registered=true|begun={boolText begun?.isSome}")
        awaitJoin dCleanupStarted
        let (won, afterFailure, deferredFailure) ← LeanIn.Task.Async.ofIO
          (LeanIn.Task.Cancel.reserveCompleted defChild.token none)
        LeanIn.Task.Async.ofIO
          (say s!"tlc2|deferred|phase=reserveCompleted|won={boolText won}|afterFailure={boolText afterFailure.isSome}|deferredFailure={boolText deferredFailure.isSome}")
        LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "deferredPrepared" e)
        resolveJoin dRelease () push
        let marker ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
        let markerItem := LeanIn.Task.Item.ofAction do
          let _ ← LeanIn.Task.Join.resolveFirst? marker push ()
          pure ()
        LeanIn.Task.Async.ofIO (show IO Unit from liftM (push markerItem))
        awaitJoin marker
        LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "deferredBodyDone" e)
        let complete? ← LeanIn.Task.Async.ofIO (dCompleteCell.atomically do pure (← get))
        match complete? with
        | none =>
            LeanIn.Task.Async.ofIO
              (say "tlc2|deferred|phase=complete|present=false")
        | some complete =>
            LeanIn.Task.Async.ofIO (say "tlc2|deferred|phase=complete|present=true")
            LeanIn.Task.Async.ofIO (complete (.ok ()))
            let _ ← LeanIn.Task.Async.await defChild
            LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc2" "deferredSettled" e)
            LeanIn.Task.Async.ofIO (emitHandleCounters "tlc2" "deferredSettled" h)
            LeanIn.Task.Async.ofIO (emitHandleMetrics "tlc2" "deferredSettled" h)
            pure ()
    pure ()
  let _ ← Runtime.run e prog
  emitExecutorCounters "tlc2" "after" e
  return 0

private def runTLC3 : IO UInt32 := do
  let e : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let h := Runtime.handle e
  let push := Runtime.sharedPush e
  emitExecutorCounters "tlc3" "initial" e
  let bodyRan ← Std.Mutex.new false
  let prog : LeanIn.Task.Async Unit := do
    let child1 ← LeanIn.Task.Async.spawn (show LeanIn.Task.Async Unit from
      LeanIn.Task.Async.ofIO (bodyRan.atomically do set true))
    LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel child1 push ())
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc3" "afterCancel" e)
    LeanIn.Task.Async.ofIO (emitHandleCounters "tlc3" "afterCancel" h)
    let drain ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let localPush ← LeanIn.Task.Async.push
    let marker : LeanIn.Task.Item := LeanIn.Task.Item.ofAction do
      let _ ← LeanIn.Task.Join.resolveFirst? drain push ()
      pure ()
    LeanIn.Task.Async.ofIO (show IO Unit from liftM (localPush marker))
    awaitJoin drain
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc3" "afterDrain" e)
    let ran ← LeanIn.Task.Async.ofIO (bodyRan.atomically do pure (← get))
    LeanIn.Task.Async.ofIO (say s!"tlc3|body|phase=child1|ran={boolText ran}")
    let child2 : LeanIn.Task.Task Nat ← LeanIn.Task.Async.spawn (show LeanIn.Task.Async Nat from pure 7)
    let v ← LeanIn.Task.Async.await child2
    LeanIn.Task.Async.ofIO (say s!"tlc3|value|phase=child2|value={v}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc3" "afterSecond" e)
    LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel child2 push 0)
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc3" "afterPostCancel" e)
    LeanIn.Task.Async.ofIO (LeanIn.Task.settleCompleted child2 push 7)
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc3" "afterDuplicateComplete" e)
    pure ()
  let _ ← Runtime.run e prog
  emitExecutorCounters "tlc3" "after" e
  return 0

private def runTLC4Accepted : IO UInt32 := do
  let e : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let h := Runtime.handle e
  emitExecutorCounters "tlc4" "initial" e
  let prog : LeanIn.Task.Async Unit := do
    let t1 ← LeanIn.Task.Async.ofIO
      (Runtime.Handle.spawn h .normal (show LeanIn.Task.Async Nat from pure 1))
    let v1 ← LeanIn.Task.Async.await t1
    LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=handleSpawn|result={v1}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "handleSpawn" e)
    let t2 ← LeanIn.Task.Async.ofIO
      (Runtime.spawnShared e (show LeanIn.Task.Async Nat from pure 2))
    let v2 ← LeanIn.Task.Async.await t2
    LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=spawnShared|result={v2}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "spawnShared" e)
    let t3 ← LeanIn.Task.Async.ofIO
      (Runtime.Spawn.spawn e .normal (show LeanIn.Task.Async Nat from pure 3))
    let v3 ← LeanIn.Task.Async.await t3
    LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=spawn|result={v3}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "spawn" e)
    let r4 ← LeanIn.Task.Async.ofIO
      (Runtime.Spawn.spawnOn e 0 (show LeanIn.Task.Async Nat from pure 4))
    match r4 with
    | .ok t4 =>
        let v4 ← LeanIn.Task.Async.await t4
        LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=spawnOn|result={v4}")
    | .error r =>
        LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=spawnOn|result={placementRefusalName r}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "spawnOn" e)
    let t5 ← LeanIn.Task.Async.ofIO
      (Runtime.Spawn.spawnCallerLaneOn e none (show LeanIn.Task.Async Nat from pure 5))
    let v5 ← LeanIn.Task.Async.await t5
    LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=spawnCallerLaneOn|result={v5}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "spawnCallerLaneOn" e)
    let t6 ← LeanIn.Task.Async.ofIO
      (Runtime.Spawn.spawnCallerLane e (show LeanIn.Task.Async Nat from pure 6))
    let v6 ← LeanIn.Task.Async.await t6
    LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=spawnCallerLane|result={v6}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "spawnCallerLane" e)
    let started ← Runtime.Pinned.start e (Runtime.Pinned.ret ())
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=pinnedStart|result=refused:{refusalName ref}")
    | .ok entry =>
        let s ← Runtime.PinnedEntry.await entry
        LeanIn.Task.Async.ofIO (say s!"tlc4|route|name=pinnedStart|result={settlementText s}")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "pinnedStart" e)
    pure ()
  let _ ← Runtime.run e prog
  emitExecutorCounters "tlc4" "acceptedAfter" e
  return 0

private def runTLC4Refusals : IO UInt32 := do
  let e : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  emitExecutorCounters "tlc4" "refusalInitial" e
  LeanIn.Sched.Executor.stop e
  let r0 ← Runtime.Spawn.spawnOn e 0 (show LeanIn.Task.Async Unit from pure ())
  say s!"tlc4|refusal|route=spawnOnStopped|outcome={placementText r0}"
  let r5 ← Runtime.Spawn.spawnOn e 5 (show LeanIn.Task.Async Unit from pure ())
  say s!"tlc4|refusal|route=spawnOnInvalid|outcome={placementText r5}"
  let h := Runtime.handle e
  emitErrorTag "tlc4" "handleSpawnStopped"
    (Runtime.Handle.spawn h .normal (show LeanIn.Task.Async Unit from pure ()))
  emitErrorTag "tlc4" "spawnSharedStopped"
    (Runtime.spawnShared e (show LeanIn.Task.Async Unit from pure ()))
  emitErrorTag "tlc4" "spawnCallerLaneOnStopped"
    (Runtime.Spawn.spawnCallerLaneOn e none (show LeanIn.Task.Async Unit from pure ()))
  emitErrorTag "tlc4" "spawnCallerLaneStopped"
    (Runtime.Spawn.spawnCallerLane e (show LeanIn.Task.Async Unit from pure ()))
  let prog : LeanIn.Task.Async Unit := do
    let started ← Runtime.Pinned.start e (Runtime.Pinned.ret ())
    match started with
    | .error ref =>
        LeanIn.Task.Async.ofIO
          (say s!"tlc4|refusal|route=pinnedStartStopped|outcome=error:{refusalName ref}")
    | .ok _ =>
        LeanIn.Task.Async.ofIO
          (say s!"tlc4|refusal|route=pinnedStartStopped|outcome=ok")
    LeanIn.Task.Async.ofIO (emitExecutorCounters "tlc4" "refusalFinal" e)
    pure ()
  let _ ← Runtime.run e prog
  emitExecutorCounters "tlc4" "refusalAfter" e
  return 0

private def runTLC5 : IO UInt32 := do
  let plain : Runtime.Executor 256 ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let metered : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.Async Nat := do
    let child : LeanIn.Task.Task Nat ← LeanIn.Task.Async.spawn (show LeanIn.Task.Async Nat from pure 7)
    LeanIn.Task.Async.await child
  let plainValue ← Runtime.run plain prog
  let meteredValue ← Runtime.run metered prog
  let plainH := Runtime.handle plain
  let meteredH := Runtime.handle metered
  say s!"tlc5|exec|kind=plain|isMetered={boolText (LeanIn.Sched.Executor.isMetered plain)}|result={plainValue}"
  emitExecutorCounters "tlc5" "plain" plain
  emitHandleCounters "tlc5" "plain" plainH
  emitHandleMetrics "tlc5" "plain" plainH
  emitExecutorMetrics "tlc5" "plain" plain
  say s!"tlc5|exec|kind=metered|isMetered={boolText (LeanIn.Sched.Executor.isMetered metered)}|result={meteredValue}"
  emitExecutorCounters "tlc5" "metered" metered
  emitHandleCounters "tlc5" "metered" meteredH
  emitHandleMetrics "tlc5" "metered" meteredH
  emitExecutorMetrics "tlc5" "metered" metered
  -- Spawning under Task.Ctx.unbound does not count on a metered executor.
  let eU : Runtime.Executor 256 ← LeanIn.Sched.Executor.newMetered LeanIn.Task.Item 256 1
  emitExecutorCounters "tlc5" "unboundBefore" eU
  let cancel ← LeanIn.Task.Cancel.new
  let sinkCell ← Std.Mutex.new (none : Option LeanIn.Task.Item)
  let sinkPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    sinkCell.atomically do set (some it)
  let ctx := LeanIn.Task.Ctx.unbound cancel sinkPush
  let handleCell ← Std.Mutex.new (none : Option (LeanIn.Task.Task Unit))
  (LeanIn.Task.Async.spawn (a := (show LeanIn.Task.Async Unit from pure ()))).step
    (fun h _ => handleCell.atomically do set (some h)) ctx
  let item? ← sinkCell.atomically do pure (← get)
  let fired ←
    match item? with
    | some it => do
        LeanIn.Task.Item.fireWith it 0
        pure true
    | none => pure false
  say s!"tlc5|unbound|phase=fired|fired={boolText fired}"
  emitExecutorCounters "tlc5" "unboundAfter" eU
  return 0

end TaskLifecycleCountersContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["TLC1"] => TaskLifecycleCountersContract.runTLC1
  | ["TLC2"] => TaskLifecycleCountersContract.runTLC2
  | ["TLC3"] => TaskLifecycleCountersContract.runTLC3
  | ["TLC4"] =>
      -- The accepted-route half runs on a live executor; the refusal half runs on a separate stopped executor.
      let _ ← TaskLifecycleCountersContract.runTLC4Accepted
      TaskLifecycleCountersContract.runTLC4Refusals
  | ["TLC5"] => TaskLifecycleCountersContract.runTLC5
  | _ =>
      IO.eprintln "task-lifecycle-counters-contract: expected one argument: TLC1, TLC2, TLC3, TLC4 or TLC5"
      return 2
