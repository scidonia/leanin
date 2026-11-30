module

import HandlerPackage
import LeanIn
import LeanIn.Async
import LeanIn.Async.Op
import LeanIn.Async.Service
import LeanIn.Task.Sync

open LeanIn

/-!
# The external package's check

Every scenario here runs a machine declared in `HandlerPackage`, on a harness clock (`Runtime.runVirtual`
advances the instant on an idle round, so no live clock is read) and a single-carrier executor. The plain
operation the handler awaits is resolved before the driver starts: awaiting a finished handle resumes in-step,
so the timer is still the first suspension and `HarnessClock.now` is the delay — the observed order does not
depend on which thread wins a race.

The generated surface is visible from here: the `#check`s name the runner, the spawner and the state type
declared by `async` in another package.
-/

#check echoHandler.run
#check echoHandler.spawn
#check echoHandler.St
#check echoHandler.St.s0

/-- A pending computation this package owns, already resolved. `Join.resolve` is how a handle is completed; the
handle is awaited through `LeanIn.Async.awaitOp` and returns its value unchanged. -/
private def resolvedOp (e : Runtime.Executor 256) (answer : ByteArray) :
    IO (LeanIn.Task.Async (Except IO.Error ByteArray)) := do
  let cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join ByteArray))
  let token ← LeanIn.Task.Cancel.new
  let h : LeanIn.Task.Task ByteArray := ⟨cell, token⟩
  LeanIn.Task.Join.resolve cell (Runtime.sharedPush e) answer
  return LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h)

private def matchesBytes (r : Except IO.Error ByteArray) (expected : ByteArray) : Bool :=
  match r with
  | .ok bytes => bytes == expected
  | .error _ => false

private def failed (r : Except IO.Error ByteArray) : Bool :=
  match r with
  | .ok _ => false
  | .error _ => true

public def main : IO UInt32 := do
  -- A timer, then a pending operation, in one external machine.
  let e1 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc1 ← Runtime.HarnessClock.new
  let clock1 := Runtime.HarnessClock.clock hc1
  let op1 ← resolvedOp e1 "pong".toUTF8
  let echo ← Runtime.runVirtual hc1 e1 (echoHandler () (Runtime.sharedPush e1) clock1 5 op1 "ping-".toUTF8)
  let atInstant ← hc1.now
  -- The same machine awaited through its generated `run` from another external machine.
  let e2 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc2 ← Runtime.HarnessClock.new
  let clock2 := Runtime.HarnessClock.clock hc2
  let op2 ← resolvedOp e2 "pong".toUTF8
  let outer ← Runtime.runVirtual hc2 e2 (outerHandler () (Runtime.sharedPush e2) clock2 5 op2 "ping-".toUTF8)
  -- The generated spawn handle, joined inside another external machine.
  let e3 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc3 ← Runtime.HarnessClock.new
  let clock3 := Runtime.HarnessClock.clock hc3
  let op3 ← resolvedOp e3 "pong".toUTF8
  let spawned ← Runtime.runVirtual hc3 e3 (spawnOuter () (Runtime.sharedPush e3) clock3 5 op3 "ping-".toUTF8)
  -- Failure delivery: an uncaught throw becomes the public EAsync's `.error`, and an awaited machine's failure
  -- reaches the caller's failure channel.
  let e4 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc4 ← Runtime.HarnessClock.new
  let direct ← Runtime.runVirtual hc4 e4 (failingHandler ())
  let e5 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc5 ← Runtime.HarnessClock.new
  let propagated ← Runtime.runVirtual hc5 e5 (outerFailing ())
  -- The service shell with a handler declared in this package: accept, run, publish, drain.
  let e6 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc6 ← Runtime.HarnessClock.new
  let clock6 := Runtime.HarnessClock.clock hc6
  let published6 ← IO.mkRef ([] : List ByteArray)
  let handler6 : LeanIn.Async.Service.Handler ByteArray ByteArray :=
    LeanIn.Async.Service.Handler.machine (fun _push acc done =>
      serviceEcho.run () clock6 acc.payload.payload done)
  let svc ← (LeanIn.Async.Service.new handler6
      (fun res => LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (published6.modify (· ++ [res]))))
      (fun _f => pure ()) (Runtime.sharedPush e6) 4 :
    IO (LeanIn.Async.Service.Service ByteArray ByteArray IO.Error))
  let serviceProg : LeanIn.Task.EAsync IO.Error Unit := do
    let acc ← LeanIn.Task.EAsync.ofAsync (LeanIn.Async.Service.accept svc "ext".toUTF8)
    match acc with
    | .full => throw (IO.userError "handler-package: the service accept was refused; the dispatch queue is full")
    | .closed => throw (IO.userError "handler-package: the service accept was refused")
    | .accepted _ => LeanIn.Task.EAsync.ofAsync (LeanIn.Async.Service.drain svc)
  let serviceOutcome ← Runtime.runVirtual hc6 e6 serviceProg
  let serviceLog ← published6.get
  Runtime.Io.stop
  let echoOk := matchesBytes echo "ping-pong".toUTF8
  let outerOk := matchesBytes outer "ping-pong!".toUTF8
  let spawnOk := matchesBytes spawned "ping-pong".toUTF8
  let failureOk := failed direct && failed propagated
  let serviceOk :=
    (match serviceOutcome with | .ok () => true | .error _ => false) && serviceLog == ["ext!".toUTF8]
  IO.println s!"handler-package|echo={echoOk}|timerStopsAt={atInstant}|outer={outerOk}|spawn={spawnOk}|\
    failure={failureOk}|service={serviceOk}"
  if echoOk && atInstant == 5 && outerOk && spawnOk && failureOk && serviceOk then
    IO.println "handler-package: external machines compiled and ran"
    return 0
  else
    IO.eprintln "handler-package: the external authoring surface did not behave as promised"
    return 1
