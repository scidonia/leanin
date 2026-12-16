module

public import Std
public import Std.Async.Timer
public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.Io


public section
/-!
# The clock seam

The runtime's time enters as a parameter. `Clock` is a record of the operations a computation needs from a clock:
a monotone reading in nanoseconds, a one-shot wait, raw schedule/scheduleCancel arms, and whether read stall
bounds are swept; `Runtime.Time.sleep`/`Runtime.Time.withTimeout` take one. `Clock.live` is today's composition: `IO.monoNanosNow` for the reading, and the libuv timer behind W1's
seam for the wait, so the production path is the same code it always was, reached through a record instead of
directly.

The second implementation is the point of the seam. `HarnessClock` keeps a virtual instant and a sorted list of
pending timers under one mutex, and `HarnessClock.advance` moves the instant forward to the earliest pending
deadline (never backward), runs a local fire outside the lock, and wakes owners for due wheel timers. A driver that installs it decides one instant at a time: nothing is registered with libuv, so no
live clock is read anywhere on a harness run, and an instant is read as a number rather than waited out.

**A harness deadline can belong to a carrier's own wheel.** When a harness clock is armed from a thread that
owns a carrier loop — the shape a handler or a program step on `runCarriers` has — the deadline is not fired by
the advancing caller. It is queued in that carrier's `timerPending`, the loop's wheel is given the harness
instant as its reading (`Io.armOnOwnCarrierLoop?`), and the owner fires it inside `CarrierLoop.driveOnce`
exactly as it fires a live timer. The harness list keeps only the deadline, so `advance` knows where to move the
instant to; after moving it, `advance` ends the owners' native parks with `Io.wakeCarrierLoops`. That is what
makes a deterministic scenario's fire happen on the loop that owns it instead of on the caller's thread. A
timer retired before it fires is different: its cancellation continuation runs on whichever thread invokes
retirement — the owning loop's thread only when the owner itself is tearing the timer down — so `onCancel` is
never assumed to be on the owner.

**A loop's wheel has one time base.** The first harness arm records that clock's identity beside its reading,
and the same clock arming again leaves the reader in place; a *different* harness clock, or a live deadline,
on a loop a harness clock has already armed is refused loudly rather than ordered against a reading it was
never measured on. A loop no harness clock has armed still reads the live clock, exactly as before, and its
first harness arm is refused if a live deadline is still pending or wheeled there.

`runVirtual` is that driver: `Runtime.runWith`, the general entry, with this clock's reading and
`HarnessClock.advance` as the idle step. When nothing can be advanced to it parks exactly as the live driver
does, which is what keeps it composable with a leaf or with another thread's delivery — and means a mode that
awaits a gate nobody resolves hangs and is bounded by a watchdog rather than mis-reported as a wrong reading.

No production primitive is added here: `Clock.live` composes two things already on the register, and
`HarnessClock` reads no clock at all — `now` is a number under a mutex, and a deadline it arms on a carrier
stays a number in that loop's wheel until the loop's owner sweeps it.
-/

namespace LeanIn.Runtime

/-- **What a computation asks of a clock.** `now` is monotone nanoseconds; `sleep d` is a one-shot wait on
whichever clock is installed, awaited as one of ours so the waiter parks rather than occupies a carrier. -/
structure Clock where
  /-- The current instant, in monotone nanoseconds. -/
  now   : IO Nat
  /-- A one-shot wait for `d` from now. -/
  sleep : Std.Time.Millisecond.Offset → Task.Async Unit
  /-- **Arm a one-shot fire** after `d`, inert if `cancel` is set by then. Unlike `sleep` this runs a raw
  action rather than parking a waiter, so a timeout that resolves a cell directly leaves no parked task for a
  winner to abandon — `withTimeout` arms its deadline this way and sets the token when its computation wins. -/
  schedule : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit
  /-- As `schedule`, with the continuation to run if the timer is retired without firing (a loop
  stop or a deadline): the sleeper is aborted rather than left parked. -/
  scheduleCancel : Std.Time.Millisecond.Offset → Task.Cancel → IO Unit → IO Unit → IO (IO Unit)
  /-- Whether a read's stall bound should be **swept** (the live clock: a slot the driver expires on its own
  timeout) or **armed** (a harness clock: an instant the driver advances to, retired exactly). -/
  swept : Bool

/-- **The production clock**: the live reading, and a `sleep` that parks the waiter and schedules its fire on
the runtime's own timing wheel (`Io.liveScheduleCancel`). The wheel is driven by the loop thread that also
services socket completions, so a deadline ends the same park a socket does and no second thread services
timers — the stdlib's `Std.Async.sleep` keeps a loop thread of its own, and that thread is what a per-request
deadline was paying two context switches for. The step schedules the fire and returns without calling `k`, so
the waiter parks on its own cell; the fire, run by the loop thread, is inert if its token is set (a winning
read cancels the loser) and otherwise enqueues the waiter's continuation on the shared route, where a carrier
runs it.

**A cancelled sleep retires its timer.** The fire alone cannot do that: a cancelled step's fire is inert, so
the wheel entry would stay on the loop until its deadline and a harness clock's first arm on that loop would
be refused for a live timer that can no longer do anything. The step therefore registers its timer's
retirement as a cancellation observer of its own token, and removes that registration both when the timer
fires and when the loop retires the timer without firing it (a teardown). An observer that runs before the
arm returns — a cancellation that outpaced it — reads a no-op from the retirement slot; the arming thread's
token check after it writes the slot retires the timer itself. Retirement is idempotent, so the overlap
between those two routes, and the case where the wheel's driver had already taken the timer as due, all end
with the same single fire-or-retire outcome the timer's own token already decides. -/
def Clock.live (_hooks : Hooks) : Clock :=
  { now   := IO.monoNanosNow
  , sleep := fun d => ⟨fun k ctx => do
      -- The timer's retirement, written once the arm returns. A cancellation observer that reads it earlier
      -- gets the no-op, and the token check after the write retires the timer on this thread instead.
      let retireRef ← Std.Mutex.new ((Pure.pure () : IO Unit))
      let retireNow : IO Unit := do
        let retire ← retireRef.atomically do get
        retire
      match ← Leaf.watchCancel ctx.cancel retireNow with
      | none =>
          -- The cancellation claimed the sleep before its timer existed, so there is nothing to retire: as
          -- before, nothing resumes the waiter, because the cancelled computation's own handle carries the
          -- outcome.
          pure ()
      | some registration =>
          let unwatch : IO Unit := Leaf.unwatchCancel ctx.cancel registration
          let fire : IO Unit := do
            unwatch
            unless ← Task.Cancel.isSet ctx.cancel do
              ctx.resumeShared (Task.Item.ofDeferred ctx (k ()))
          let now0 ← IO.monoNanosNow
          let retire ←
            try
              Io.liveScheduleCancel (now0 + d.toInt.toNat * 1000000) ctx.cancel fire unwatch
            catch e =>
              -- The arm refused before it queued anything (a loop a harness clock drives), so the observer
              -- has no timer to retire and must not outlive the failed arm.
              unwatch
              throw e
          retireRef.atomically do set retire
          -- A cancellation that drained the observer before the slot was written retired nothing, so it is
          -- applied here, on the thread that armed the timer.
          if ← Task.Cancel.isSet ctx.cancel then retire⟩
  , schedule := fun d cancel fire => do
      let now0 ← IO.monoNanosNow
      Io.liveSchedule (now0 + d.toInt.toNat * 1000000) cancel fire
  , scheduleCancel := fun d cancel fire onCancel => do
      let now0 ← IO.monoNanosNow
      Io.liveScheduleCancel (now0 + d.toInt.toNat * 1000000) cancel fire onCancel
  , swept := true }

/-- The virtual clock's state: the current instant and its pending timers, sorted by instant and FIFO on
ties. `timers` are the deadlines the advancing thread fires itself; `wheel` are deadlines armed on a
carrier's own wheel, whose owner fires them — the harness keeps the instant alone so an advance knows where
to move to and which owners to wake. This is the clock's data and nothing else: the identity that tells two
clocks apart belongs to the clock value, not here, so no state can carry a borrowed identity. -/
structure HarnessState where
  /-- Virtual nanoseconds. -/
  now    : Nat := 0
  /-- The pending timers, earliest first: identity, instant, fire. -/
  timers : List (Nat × Nat × IO Unit) := []
  /-- The deadlines armed on carrier wheels, earliest first: marker identity, instant. -/
  wheel  : List (Nat × Nat) := []
  /-- The next timer identity. -/
  nextId : Nat := 0
deriving Inhabited

/-- One harness clock's concrete state: the virtual instant, its timers and its wheel markers under one lock,
beside the identity token fixed for the value's lifetime. Nothing outside this module can name this structure
or reach either field: the public `HarnessClock` is an abstract type whose operations are the private spec
below, so no eliminator hands out the token or the mutable state. -/
private structure HarnessClockImpl where
  /-- The virtual instant, its pending timers, and its wheel markers, under one lock. -/
  state : Std.Mutex HarnessState
  /-- This clock's stable identity token, obtained from Io by `harnessClockNew` and fixed for the value's
  lifetime. No accessor hands it out and the state does not hold it, so it cannot be copied onto a different
  state. -/
  clockId : Io.WheelClockId

/-- A harness clock at virtual instant zero with nothing pending, carrying a fresh identity token of its own. -/
private def harnessClockNew : IO HarnessClockImpl := do
  let state ← Std.Mutex.new ({} : HarnessState)
  let id ← Io.WheelClockId.fresh
  return ⟨state, id⟩

private def harnessClockNow (hc : HarnessClockImpl) : IO Nat :=
  hc.state.atomically do return (← get).now

private def harnessClockPending (hc : HarnessClockImpl) : IO Nat :=
  hc.state.atomically do return (← get).timers.length + (← get).wheel.length

private def harnessClockScheduleId (hc : HarnessClockImpl) (instant : Nat) (fire : IO Unit) : BaseIO Nat :=
  hc.state.atomically do
    let s ← get
    let id := s.nextId
    let rec ins : List (Nat × Nat × IO Unit) → List (Nat × Nat × IO Unit)
      | []              => [(id, instant, fire)]
      | (i, t, f) :: rest =>
          if instant < t then (id, instant, fire) :: (i, t, f) :: rest else (i, t, f) :: ins rest
    set { s with timers := ins s.timers, nextId := id + 1 }
    return id

private def harnessClockSchedule (hc : HarnessClockImpl) (instant : Nat) (fire : IO Unit) : BaseIO Unit := do
  let _ ← harnessClockScheduleId hc instant fire

private def harnessClockCancelTimer (hc : HarnessClockImpl) (id : Nat) : IO Unit := do
  let taken ← hc.state.atomically do
    let s ← get
    let (hit, rest) := s.timers.partition (fun (i, _, _) => i == id)
    set { s with timers := rest }
    return hit
  for (_, _, fire) in taken do fire

private def harnessClockScheduleWheel (hc : HarnessClockImpl) (instant : Nat) : BaseIO Nat :=
  hc.state.atomically do
    let s ← get
    let id := s.nextId
    let rec ins : List (Nat × Nat) → List (Nat × Nat)
      | []              => [(id, instant)]
      | (i, t) :: rest =>
          if instant < t then (id, instant) :: (i, t) :: rest else (i, t) :: ins rest
    set { s with wheel := ins s.wheel, nextId := id + 1 }
    return id

private def harnessClockCancelWheelTimer (hc : HarnessClockImpl) (id : Nat) : IO Unit := do
  hc.state.atomically do
    let s ← get
    set { s with wheel := s.wheel.filter (fun (i, _) => i != id) }

/-- What one advance took: nothing, a local fire to run on the advancing thread, or a wheel deadline whose
owner must be woken. -/
private inductive HarnessStep where
  | idle
  | localFire (fire : IO Unit)
  | wheelDue

/-- Whether a wheel deadline is now due, so an advance that ran a local fire still ends the owners' parks.
Read after the step, outside the lock. -/
private def harnessClockWheelDueNow (hc : HarnessClockImpl) : IO Bool :=
  hc.state.atomically do
    let s ← get
    return s.wheel.any (fun (_, t) => t ≤ s.now)

private def harnessClockAdvance (hc : HarnessClockImpl) : IO Bool := do
  let step ← hc.state.atomically do
    let s ← get
    match s.timers, s.wheel with
    | [], [] => return HarnessStep.idle
    | (_, instant, fire) :: rest, [] =>
        set { s with now := max s.now instant, timers := rest }
        return (HarnessStep.localFire fire)
    | [], (_, instant) :: rest =>
        set { s with now := max s.now instant, wheel := rest }
        return HarnessStep.wheelDue
    | (_, instant, fire) :: rest, (_, wheelInstant) :: wheelRest =>
        if wheelInstant < instant then
          set { s with now := max s.now wheelInstant, wheel := wheelRest }
          return HarnessStep.wheelDue
        else
          set { s with now := max s.now instant, timers := rest }
          return (HarnessStep.localFire fire)
  match step with
  | .idle => return false
  | .localFire fire =>
      fire
      if ← harnessClockWheelDueNow hc then Io.wakeCarrierLoops
      return true
  | .wheelDue =>
      Io.wakeCarrierLoops
      return true

/-- Arm one one-shot on the harness clock, choosing the route by the calling thread. On a thread that owns a
carrier loop the deadline goes to that loop's own wheel, and the loop's time base is checked first: the first
arm records this clock's identity and reading, a repeat from the same clock keeps the reader it already has,
and a loop already driven by another clock — or still carrying a live timer — is refused loudly rather than
ordered against a reading it was never measured on. The advance marker and the deadline are recorded in one
step after that check, so a refused arm leaves nothing behind. The owner fires the deadline exactly as it fires
a live timer; a retirement that wins runs `onCancel` on the thread that invokes it — the owner's thread only
when the owner itself retires the timer. On a thread with no loop the deadline joins the harness list and the
advancing driver fires it, which is the shape `runVirtual` has always used. Returns the retirement call, which
removes both halves on the carrier route, and drops the wheel marker even when `onCancel` throws. -/
private def harnessClockArmCancel (hc : HarnessClockImpl) (instant : Nat) (cancel : Task.Cancel)
    (fire onCancel : IO Unit) : IO (IO Unit) := do
  if ← Io.ownsCarrierLoop then
    let clockId := hc.clockId
    let recordMarker : IO Nat := do let marker ← harnessClockScheduleWheel hc instant; return marker
    match ← Io.armOnOwnCarrierLoop? clockId (harnessClockNow hc) instant cancel fire onCancel recordMarker with
    | some (marker, retire) =>
        return (do try retire finally harnessClockCancelWheelTimer hc marker)
    | none =>
        throw (.userError
          "HarnessClock: the carrier loop that owns this timer disappeared before it was armed")
  else
    let id ← harnessClockScheduleId hc instant (do
      if ← Task.Cancel.isSet cancel then onCancel else fire)
    return (harnessClockCancelTimer hc id : IO Unit)

/-- A harness deadline as an offset in monotone nanoseconds, the unit `Clock.now` reports and the one
`Clock.live` converts its deadlines to: the virtual instant is nanoseconds, so a millisecond offset is
scaled before it is added. -/
private def harnessClockOffsetNanos (d : Std.Time.Millisecond.Offset) : Nat :=
  d.toInt.toNat * 1000000

private def harnessClockClock (hc : HarnessClockImpl) : Clock :=
  { now   := harnessClockNow hc
  , sleep := fun d => ⟨fun k ctx => do
      let fire : IO Unit := do ctx.resumeShared (Task.Item.ofDeferred ctx (k ()))
      let now0 ← harnessClockNow hc
      let _ ← harnessClockArmCancel hc (now0 + harnessClockOffsetNanos d) ctx.cancel fire fire
      return ()⟩
  , schedule := fun d cancel fire => do
      let now0 ← harnessClockNow hc
      let _ ← harnessClockArmCancel hc (now0 + harnessClockOffsetNanos d) cancel fire (pure ())
  , scheduleCancel := fun d cancel fire onCancel => do
      let now0 ← harnessClockNow hc
      harnessClockArmCancel hc (now0 + harnessClockOffsetNanos d) cancel fire onCancel
  , swept := false }

private def harnessClockClockWithWake (hc : HarnessClockImpl) (push : Task.Item → BaseIO Unit) : Clock :=
  let base := harnessClockClock hc
  { base with
    schedule := fun d cancel fire => do
      base.schedule d cancel fire
      push (Task.Item.ofAction (pure ()))
    scheduleCancel := fun d cancel fire onCancel => do
      let retire ← base.scheduleCancel d cancel fire onCancel
      push (Task.Item.ofAction (pure ()))
      return retire }

namespace HarnessClock

/-- The operations behind a harness clock, kept in a private spec so the public type has no public eliminator:
no `casesOn` can hand out the identity token or the mutable state behind an instance. -/
private structure Spec where
  /-- The clock value's own type. -/
  ty : Type
  /-- Make a clock at virtual instant zero with a fresh identity token. -/
  create : IO ty
  now : ty → IO Nat
  pending : ty → IO Nat
  scheduleId : ty → Nat → IO Unit → BaseIO Nat
  schedule : ty → Nat → IO Unit → BaseIO Unit
  cancelTimer : ty → Nat → IO Unit
  scheduleWheel : ty → Nat → BaseIO Nat
  cancelWheelTimer : ty → Nat → IO Unit
  advance : ty → IO Bool
  clock : ty → Clock
  clockWithWake : ty → (Task.Item → BaseIO Unit) → Clock

private def specImpl : Spec where
  ty := HarnessClockImpl
  create := harnessClockNew
  now := harnessClockNow
  pending := harnessClockPending
  scheduleId := harnessClockScheduleId
  schedule := harnessClockSchedule
  cancelTimer := harnessClockCancelTimer
  scheduleWheel := harnessClockScheduleWheel
  cancelWheelTimer := harnessClockCancelWheelTimer
  advance := harnessClockAdvance
  clock := harnessClockClock
  clockWithWake := harnessClockClockWithWake

private opaque spec : Spec := specImpl

end HarnessClock

/-- **A clock the harness drives.** Nothing is registered with libuv: a local instant is a number and its fire
a list element, and a deadline armed on a carrier's wheel is a number that loop's owner sweeps.

Construction is sealed: `HarnessClock.new` is the only way to make one, and it asks Io for a fresh identity
token while making the clock's state. A copy of this value keeps the identity of the value it was copied from
— it is the same clock — while two clocks made by `new` differ, which is what lets a carrier loop accept a
repeat arm from one clock and refuse an arm from another. The type is abstract: its implementation and its
operations are the private spec above, so no public eliminator reaches the token or the mutable state, and an
ordinary caller cannot pair an identity already in use with a state of its own. -/
def HarnessClock : Type := (HarnessClock.spec).ty

/-- A harness clock at virtual instant zero with nothing pending, carrying a fresh identity token of its own.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.new : IO HarnessClock := (HarnessClock.spec).create

/-- The current virtual instant — the reading a scenario compares its stated instants against.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.now (hc : HarnessClock) : IO Nat := (HarnessClock.spec).now hc

/-- How many deadlines the advance has not yet moved to: local timers and carrier-wheel markers alike. A
carrier timer fires when its owner sweeps a `now` at or past its deadline; the marker is taken by the advance
that moves the instant there, so a timer armed at the current instant may already have fired while its marker
still counts until the next advance.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.pending (hc : HarnessClock) : IO Nat := (HarnessClock.spec).pending hc

/-- **Schedule a fire at `instant`**, keeping the list sorted and FIFO among equal instants.

The insertion alone is not a wake. A harness instant lives in this list, not in libuv's wheel; the thread that
must reach a *local* deadline is the driver, parked on the executor's condition variable, and
`HarnessClock.clockWithWake` is the composition that supplies that wake. A deadline armed on a carrier's own
wheel takes that loop's route instead (`Io.armOnOwnCarrierLoop?`, whose `npUvCtxWheelWake` ends the owner's
park) and is recorded by `scheduleWheel`, not here.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.scheduleId (hc : HarnessClock) (instant : Nat) (fire : IO Unit) : BaseIO Nat :=
  (HarnessClock.spec).scheduleId hc instant fire

/-- **Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.schedule (hc : HarnessClock) (instant : Nat) (fire : IO Unit) : BaseIO Unit :=
  (HarnessClock.spec).schedule hc instant fire

/-- Retire one harness timer by identity. A timer the driver has already taken is not here; its fire closure
reads the token the caller set and runs `onCancel` itself.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.cancelTimer (hc : HarnessClock) (id : Nat) : IO Unit :=
  (HarnessClock.spec).cancelTimer hc id

/-- **Record a deadline an owner's wheel is owed**, keeping the markers sorted by instant and FIFO among equal
ones. The marker is only the instant the advance moves to and the fact that an owner must be woken; the
`WheelTimer` itself stays on the carrier's loop, which is why nothing here is fired. A marker whose loop is
torn down before the advance is harmless: the advance still moves to the armed instant, and the wake reaches
whichever owners are still registered.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.scheduleWheel (hc : HarnessClock) (instant : Nat) : BaseIO Nat :=
  (HarnessClock.spec).scheduleWheel hc instant

/-- Drop one wheel marker by identity: the timer was retired on its loop, so the advance should not move to
its instant for it. Like the local path, a marker the advance has already taken is not here.
**Awaitability:** io — synchronous IO action; not machine-awaitable. -/
def HarnessClock.cancelWheelTimer (hc : HarnessClock) (id : Nat) : IO Unit :=
  (HarnessClock.spec).cancelWheelTimer hc id

/-- **Advance to the earliest pending deadline.** The instant moves forward (never back, even when a timer is
armed behind an advance already in flight); a local deadline's fire runs here, outside the lock, exactly as
before; a carrier-wheel deadline only moves the instant and wakes the owners, which fire it on their own
thread. `false` when nothing is pending — the driver then parks as the live one does.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def HarnessClock.advance (hc : HarnessClock) : IO Bool := (HarnessClock.spec).advance hc

/-- **The clock this harness drives.** Its `sleep` schedules a fire and returns: the wait is a deadline, and
the fire runs when the driver advances to it, resuming the awaiter on the driver's own thread.

**On a carrier the timer is that carrier's own.** When `sleep`, `schedule` or `scheduleCancel` runs on a
thread that owns a carrier loop, the deadline is queued in that loop's wheel and the loop's owner fires it,
exactly as the live clock's timers are; a timer retired without firing runs its `onCancel` on whichever thread
invokes retirement, not necessarily on the owning loop. The harness instant is installed as that loop's wheel
reading at the same time, so advancing the clock is all the owner needs; the harness list keeps the deadline so
the advance knows where to move. On a thread with no loop — `runVirtual`'s driver, a plain caller — the deadline
stays in the harness list and the advancing thread fires it, which is the behavior every existing user has.

The fire takes the **shared** route, and it is the general rule for a resume that is not a step's own
re-enqueue: an expiry is an *event*, not the sleeping step re-scheduling itself, and the thread that advances the
clock is not the sleeper's worker in general — so the delivery goes through the inject, whose push unparks a
parked waiter under its own lock, rather than onto a worker's own queue from another thread. The continuation
itself is `Item.ofDeferred`, so it still carries the sleeping computation's token and a route read at the index it
is fired with.

Pushing on the *sleeper's* local route was considered and rejected. It is owner-made under `runVirtual` —
`runWith` drives worker `0` on the calling thread, so there the advancer and the sleeper's worker coincide —
but that is a *caller's* convention, and the carrier route makes the mismatch plain: the advancing caller owns
no worker queue, and a fire the owner runs is delivered to whichever worker the inject hands it to. A step's
own re-enqueue is the only resume that may take the local route; every other one takes the shared route, and
this is one of them. -/
def HarnessClock.clock (hc : HarnessClock) : Clock := (HarnessClock.spec).clock hc

/-- **The harness clock, composed with the executor wake a virtual driver needs.**

A timer armed from a thread other than the driver's — a raw resume on the loop's thread, say — strands
without this: the driver advances the harness clock only on an idle round, and a driver already parked on the
executor's condition variable receives no idle round for an arm. `push` is the off-carrier route (an
executor's `sharedPush`); the arm schedules the instant and then pushes a no-op item whose notification wakes
the park, and the driver's next idle round advances to it. A timer armed *before* the driver parks needs
nothing more than `clock`, which is why both exist. -/
def HarnessClock.clockWithWake (hc : HarnessClock) (push : Task.Item → BaseIO Unit) : Clock :=
  (HarnessClock.spec).clockWithWake hc push

/-- **Run a computation with a harness clock driving it.** The general driver with this clock's reading for the
metered path and one advance per idle round for the pool-empty wait.
**Awaitability:** driver — runtime/executor driver or lifecycle entry; not machine-awaitable. -/
def runVirtual (hc : HarnessClock) (e : Executor cap) (a : Task.Async α) : IO α :=
  runWith e (HarnessClock.now hc) (HarnessClock.advance hc) a

end LeanIn.Runtime

end
