import LeanIn.Runtime.Clock
import LeanIn.Runtime.Time

/-!
# Live clock cancellation contracts

## CL1 — a cancelled live sleep retires its timer

A standalone LeanIn application caller. One fresh single-worker executor, the production clock, one harness
clock, and one `Runtime.withCarrierLoop` loop that stays alive across both clock operations.

Inside one `Runtime.runOn` computation it spawns a child whose wrapper arms a 60 s `Clock.live.sleep`, marks the
arm only after the sleep step has returned, and then holds the loop's driver inside that step on a one-shot
release promise. A separate `IO.asTask` cancellation actor waits for the arm mark, cancels the child through the
public `Task.cancel`, and only then resolves the release. Once the await returns, the caller arms the public
`HarnessClock` clock on the same loop, which is the observation: the timer the cancelled sleep armed is gone, so
the first harness arm must return.

The record carries the four sequence numbers the recorder handed out at the actual event sites and the arm's own
result. Nothing here reads a timer queue, calls an `Io` timer operation, asserts an elapsed time, or claims a
fire: the promises are ordering gates, not clock or timer fakes.
-/

open LeanIn

namespace ClockLiveCancelContract

/-- A mutex-guarded event recorder. Each mark takes the next sequence number at the site recording it, so two
sites cannot share one and a site that never ran leaves no entry. -/
structure Recorder where
  state : Std.Mutex (Nat × List (String × Nat))

def Recorder.new : IO Recorder :=
  return ⟨← Std.Mutex.new (0, [])⟩

/-- Assign the next sequence number at an event site. -/
def Recorder.mark (r : Recorder) (site : String) : IO Nat :=
  r.state.atomically do
    let (next, sites) ← get
    let n := next + 1
    set (n, sites ++ [(site, n)])
    return n

/-- The number a site was given, or none when it never marked. -/
def Recorder.seq? (r : Recorder) (site : String) : IO (Option Nat) :=
  r.state.atomically do
    let (_, sites) ← get
    return (sites.find? (fun entry => entry.1 == site)).map (·.2)

/-- A record field. An unmarked site is emitted empty, which the fixture rejects instead of reading it as a
number. -/
def field (name : String) (value : Option Nat) : String :=
  let text := match value with
    | some n => toString n
    | none   => ""
  name ++ "=" ++ text

/-- The harness arm's outcome: the public call returned (`ok`) or threw (`refused`), with its own text. -/
structure ArmOutcome where
  result : String
  refusal : Option String := none

/-- The spawned child: arm the live sleep, report the arm once the sleep step has returned, then keep this step —
and with it the loop's driver — parked on the release promise. -/
def sleeper (clock : Runtime.Clock) (rec : Recorder) (armed release : IO.Promise Unit) :
    LeanIn.Task.Async Unit :=
  ⟨fun k ctx => do
    (clock.sleep (Std.Time.Millisecond.Offset.ofNat 60000)).step (fun _ _ => pure ()) ctx
    let _ ← rec.mark "arm"
    IO.Promise.resolve () armed
    IO.wait (IO.Promise.result! release)
    k () ctx⟩

/-- The one `runOn` computation CL1 observes: spawn the sleeper, start the single cancellation actor, await the
sleeper, then arm the harness clock on the loop that is still the caller's own. The refusal of that arm is
caught here and recorded; nothing else is caught. -/
def scenario (e : Runtime.Executor 256) (clock : Runtime.Clock) (hc : Runtime.HarnessClock)
    (rec : Recorder) (armed release : IO.Promise Unit) : LeanIn.Task.Async ArmOutcome := do
  let child := sleeper clock rec armed release
  let sleeperHandle ← LeanIn.Task.Async.spawn child
  let canceller ← LeanIn.Task.Async.ofIO (IO.asTask (do
    IO.wait (IO.Promise.result! armed)
    let _ ← rec.mark "cancel-start"
    LeanIn.Task.Task.cancel sleeperHandle (Runtime.sharedPush e) ()
    let _ ← rec.mark "cancel-done"
    IO.Promise.resolve () release) _root_.Task.Priority.dedicated)
  let _ ← LeanIn.Task.Async.await sleeperHandle
  let _ ← LeanIn.Task.Async.ofIO (IO.wait canceller)
  let harness := Runtime.HarnessClock.clock hc
  LeanIn.Task.Async.ofIO do
    let token ← LeanIn.Task.Cancel.new
    try
      let retire ← harness.scheduleCancel (Std.Time.Millisecond.Offset.ofNat 10) token (pure ()) (pure ())
      retire
      let _ ← rec.mark "harness-attempt"
      return { result := "ok" }
    catch error =>
      let _ ← rec.mark "harness-attempt"
      return { result := "refused", refusal := some (toString error) }

def CL1 : IO UInt32 := do
  let rec ← Recorder.new
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let hc ← Runtime.HarnessClock.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let armed ← (IO.Promise.new : IO (IO.Promise Unit))
  let release ← (IO.Promise.new : IO (IO.Promise Unit))
  let outcome ← Runtime.withCarrierLoop fun lp =>
    Runtime.runOn lp e (scenario e clock hc rec armed release)
  let armSeq ← rec.seq? "arm"
  let cancelStartSeq ← rec.seq? "cancel-start"
  let cancelDoneSeq ← rec.seq? "cancel-done"
  let harnessAttemptSeq ← rec.seq? "harness-attempt"
  let seqs := s!"CL1|{field "armSeq" armSeq}|{field "cancelStartSeq" cancelStartSeq}"
  let tail := s!"{field "cancelDoneSeq" cancelDoneSeq}|{field "harnessAttemptSeq" harnessAttemptSeq}"
  IO.println s!"{seqs}|{tail}|harnessResult={outcome.result}"
  if let some text := outcome.refusal then
    IO.println s!"CL1refusal|{text}"
  return 0

/-!
## CL2 — a value-winning `withTimeout` retires its cancelled deadline

The primary case enters one fresh carrier loop, runs a 60 s `Runtime.Time.withTimeout` whose computation returns an
immediate value, and only after the public result is `some` — the computation won, so the timeout set its
timer's token — makes the first public `Runtime.HarnessClock.clock hc` arm on that same loop with a 10 ms
offset, retiring it on success. The arm's outcome is the observation: a cancelled deadline still queued or
wheeled on the loop's time base refuses it.

The control uses a separate fresh executor, loop, hooks and harness clock, and keeps a genuinely live
`Clock.live.scheduleCancel` deadline — a fresh unset token, a 60 s offset, and no-op fire and cancellation
actions — active while it attempts the first public harness arm there. That arm must be refused, because a
live deadline still occupies the loop's time base.

Nothing here reads a timer queue, counts timers, asserts a fire, an elapsed duration, a clock reading, or error
text: the two public arm outcomes are the whole record.
-/

/-- Make the public harness arm on this thread's carrier loop and retire what it returned. The catch covers only
the public call: a return from `arm` is `ok`, and a throw is `refused` with its own text. Retiring a successful
arm happens outside that catch, so a retirement failure propagates instead of being reported as a refusal. The
loop is assumed to be the calling thread's own, as `runOn` establishes for the continuation it drives. -/
private def firstHarnessArm (arm : IO (IO Unit)) : IO ArmOutcome := do
  let attempt : Except String (IO Unit) ←
    try
      pure (Except.ok (← arm))
    catch error =>
      pure (Except.error (toString error))
  match attempt with
  | .error text => return { result := "refused", refusal := some text }
  | .ok retire =>
      retire
      return { result := "ok" }

/-- The primary case's one `runOn` computation: win a 60 s `withTimeout` with an immediate value, then make the
first public harness arm on this same loop. `none` when the public timeout result was not the computation's
value — a fixture precondition the caller reports rather than an arm observation. -/
def primaryArm (clock : Runtime.Clock) (hc : Runtime.HarnessClock) :
    LeanIn.Task.Async (Option ArmOutcome) := do
  let won ← Runtime.Time.withTimeout clock (Std.Time.Millisecond.Offset.ofNat 60000)
    (pure () : LeanIn.Task.Async Unit)
  match won with
  | none => return none
  | some () =>
      let outcome ← LeanIn.Task.Async.ofIO do
        let token ← LeanIn.Task.Cancel.new
        firstHarnessArm ((Runtime.HarnessClock.clock hc).scheduleCancel
          (Std.Time.Millisecond.Offset.ofNat 10) token (pure ()) (pure ()))
      return (some outcome)

/-- The control case's one `runOn` computation: arm a live deadline on a fresh loop, attempt the first public
harness arm there while it stays live, then retire the live deadline and any arm the unexpected success path
left behind. -/
def controlArm (clock : Runtime.Clock) (hc : Runtime.HarnessClock) : LeanIn.Task.Async ArmOutcome :=
  LeanIn.Task.Async.ofIO do
    let liveToken ← LeanIn.Task.Cancel.new
    let retireLive ← clock.scheduleCancel (Std.Time.Millisecond.Offset.ofNat 60000) liveToken
      (pure ()) (pure ())
    let token ← LeanIn.Task.Cancel.new
    let outcome ← firstHarnessArm ((Runtime.HarnessClock.clock hc).scheduleCancel
      (Std.Time.Millisecond.Offset.ofNat 10) token (pure ()) (pure ()))
    retireLive
    return outcome

def CL2 : IO UInt32 := do
  let hooks ← Runtime.Hooks.new
  let clock := Runtime.Clock.live hooks
  let hc ← Runtime.HarnessClock.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let primary ← Runtime.withCarrierLoop fun lp =>
    Runtime.runOn lp e (primaryArm clock hc)
  let some primaryOutcome := primary
    | do
        IO.eprintln "CL2 setup: Runtime.Time.withTimeout did not return the computation's value, so no timeout-cancelled deadline was left for the harness arm"
        return 1
  let controlHooks ← Runtime.Hooks.new
  let controlClock := Runtime.Clock.live controlHooks
  let controlHc ← Runtime.HarnessClock.new
  let controlE ← Sched.Executor.new LeanIn.Task.Item 256 1
  let controlOutcome ← Runtime.withCarrierLoop fun lp =>
    Runtime.runOn lp controlE (controlArm controlClock controlHc)
  IO.println s!"CL2|cancelledWinnerArm={primaryOutcome.result}|liveTimerControl={controlOutcome.result}"
  return 0

end ClockLiveCancelContract

/-- `clock-live-cancel-contract [CL1|CL2]`; no argument runs CL1. -/
def main (args : List String) : IO UInt32 :=
  match args with
  | [] | ["CL1"] => ClockLiveCancelContract.CL1
  | ["CL2"] => ClockLiveCancelContract.CL2
  | other => do
      IO.eprintln s!"usage: clock-live-cancel-contract [CL1|CL2], got {other}"
      return 2
