module

public import Std
public import LeanIn
public import LeanIn.Async
public import LeanIn.Task.Sync

public section

/-!
# Probes for awaited channel operations in compiled machines

These machines exercise the result-type recognition for `LeanIn.Task.Sync.Channel.recv` and
`Channel.send` awaited through `awaitOp`. Each machine binds the result without an ascription, lets it live
across a second suspension (`sleepRaw` on a `HarnessClock`), and returns it; the driver records the runtime's
delivered value. Every mode also runs the ascribed control through the same renderer, and the other channel
direction through the typed spelling, in the same invocation.

The machines run as the root computation of `Runtime.runVirtual` against a fresh single-carrier executor and
harness clock; nothing reads a live clock, a network service, or an external system.
-/

open LeanIn
open LeanIn.Task.Sync

namespace LeanIn.Test

/-- The payload the probes send and receive. -/
private def probePayload : Nat := 41

/-- The un-ascribed receive: fully qualified `Channel.recv`, with `r` live across the second suspension. -/
async def ac1RecvUnasc (u : Unit) (ch : LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.Sync.RecvResult Nat := do
  let r := await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

/-- The ascribed control for the receive: the same body with the result type written down. -/
async def ac1RecvAscribed (u : Unit) (ch : LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.Sync.RecvResult Nat := do
  let r : LeanIn.Task.Sync.RecvResult Nat :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.recv ch))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

/-- An un-ascribed send through the namespace-open `Channel.send` spelling, its result live across a
second suspension. -/
async def ac1SendTyped (u : Unit) (ch : LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.Sync.SendResult := do
  let s := await (LeanIn.Async.awaitOp push (Channel.send ch probePayload))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return s

/-- The un-ascribed send: fully qualified `Channel.send`, with `s` live across the second suspension. -/
async def ac2SendUnasc (u : Unit) (ch : LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.Sync.SendResult := do
  let s := await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch probePayload))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return s

/-- The ascribed control for the send: the same body with the result type written down. -/
async def ac2SendAscribed (u : Unit) (ch : LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.Sync.SendResult := do
  let s : LeanIn.Task.Sync.SendResult :=
    await (LeanIn.Async.awaitOp push (LeanIn.Task.Sync.Channel.send ch probePayload))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return s

/-- An un-ascribed receive through the namespace-open `Channel.recv` spelling, its result live across a
second suspension. -/
async def ac2RecvTyped (u : Unit) (ch : LeanIn.Task.Sync.Channel Nat)
    (push : LeanIn.Task.Item → BaseIO Unit) (clock : LeanIn.Runtime.Clock) :
    LeanIn.Task.Sync.RecvResult Nat := do
  let r := await (LeanIn.Async.awaitOp push (Channel.recv ch))
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

/-- A result-bearing callee for the spawn-and-join probes: deliver its threaded payload. -/
async def ajChild (c : Unit) (payload : Nat) : Nat := do
  return payload

/-- A result-bearing callee that fails: its completion cell resolves with the `.error` payload. -/
async def ajChildFail (c : Unit) (payload : Nat) : Nat := do
  throw (IO.userError s!"aj1-callee-failed-{payload}")

/-- The un-ascribed spawn-and-join: the spawned cell and the joined result are both typed by the compiler,
and the joined `Except IO.Error Nat` is live across the second suspension. -/
async def ajJoinUnasc (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Except IO.Error Nat := do
  let cell := await (ajChild.spawn push () probePayload)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

/-- The failing-callee path: the joiner receives the callee's `.error` typed without an ascription. -/
async def ajJoinError (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Except IO.Error Nat := do
  let cell := await (ajChildFail.spawn push () probePayload)
  let r := await (LeanIn.Runtime.RawCell.await cell)
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

/-- The ascribed control: the pre-existing explicit cell-and-result annotations still compile and deliver. -/
async def ajJoinAscribed (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) : Except IO.Error Nat := do
  let cell : LeanIn.Runtime.RawCell (Except IO.Error Nat) :=
    await (ajChild.spawn push () probePayload)
  let r : Except IO.Error Nat := await (LeanIn.Runtime.RawCell.await cell)
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  return r

/-- Render a receive result as the probe record's outcome text. -/
private def recvResultText : RecvResult Nat → String
  | .value v => s!"value:{v}"
  | .empty => "empty"
  | .closed => "closed"

/-- Render a send result as the probe record's outcome text. -/
private def sendResultText : SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

/-- The outcome text of a driver run, with a machine failure recorded as `error` rather than a missing
field. -/
private def outcomeText {α : Type} (render : α → String) : Except IO.Error α → String
  | .ok v => render v
  | .error _ => "error"

/-- Drive a result-bearing receive machine against a fresh channel preloaded with `value`. -/
private def runRecvProbe
    (machine : Unit → LeanIn.Task.Sync.Channel Nat → (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Runtime.Clock → LeanIn.Task.EAsync IO.Error (LeanIn.Task.Sync.RecvResult Nat))
    (value : Nat) : IO (Except IO.Error (LeanIn.Task.Sync.RecvResult Nat)) := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let push := Runtime.sharedPush e
  let _ ← LeanIn.Task.Sync.Channel.trySend ch value push
  Runtime.runVirtual hc e (machine () ch push clock)

/-- Drive a result-bearing send machine against a fresh empty channel. -/
private def runSendProbe
    (machine : Unit → LeanIn.Task.Sync.Channel Nat → (LeanIn.Task.Item → BaseIO Unit) →
      LeanIn.Runtime.Clock → LeanIn.Task.EAsync IO.Error LeanIn.Task.Sync.SendResult) :
    IO (Except IO.Error LeanIn.Task.Sync.SendResult) := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let push := Runtime.sharedPush e
  Runtime.runVirtual hc e (machine () ch push clock)

/-- **AC1** — the typed channel receive probe: the un-ascribed receive, the ascribed control, and the
typed send side, all driven through the public executor entry point. -/
private def runAc1 : IO UInt32 := do
  let unasc ← runRecvProbe ac1RecvUnasc probePayload
  let ascribed ← runRecvProbe ac1RecvAscribed probePayload
  let sent ← runSendProbe ac1SendTyped
  match unasc, ascribed, sent with
  | .error err, _, _ => IO.eprintln s!"awaitcontrols: AC1 un-ascribed receive failed: {err}"
  | _, .error err, _ => IO.eprintln s!"awaitcontrols: AC1 ascribed receive failed: {err}"
  | _, _, .error err => IO.eprintln s!"awaitcontrols: AC1 typed send failed: {err}"
  | _, _, _ => pure ()
  IO.println s!"awaitable|scenario=AC1|payload={probePayload}|\
    unascRecv={outcomeText recvResultText unasc}|\
    ascribedRecv={outcomeText recvResultText ascribed}|\
    typedSend={outcomeText sendResultText sent}"
  return 0

/-- Render a joined machine result as the probe record's outcome text. -/
private def joinResultText : Except IO.Error Nat → String
  | .ok v => s!"ok:{v}"
  | .error err => s!"error:{err}"

/-- Drive a spawn-and-join machine against a fresh single-carrier executor and harness clock. -/
private def runJoinProbe
    (machine : Unit → (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Runtime.Clock →
      LeanIn.Task.EAsync IO.Error (Except IO.Error Nat)) :
    IO (Except IO.Error (Except IO.Error Nat)) := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let push := Runtime.sharedPush e
  Runtime.runVirtual hc e (machine () push clock)

/-- **AJ1** — the typed spawn-and-join probe: the un-ascribed ok join, the failing-callee join, and the
ascribed join control, all driven through the public executor entry point. -/
private def runAj1 : IO UInt32 := do
  let unasc ← runJoinProbe ajJoinUnasc
  let failed ← runJoinProbe ajJoinError
  let ascribed ← runJoinProbe ajJoinAscribed
  match unasc, failed, ascribed with
  | .error err, _, _ => IO.eprintln s!"awaitcontrols: AJ1 un-ascribed join failed: {err}"
  | _, .error err, _ => IO.eprintln s!"awaitcontrols: AJ1 error-path join failed: {err}"
  | _, _, .error err => IO.eprintln s!"awaitcontrols: AJ1 ascribed join failed: {err}"
  | _, _, _ => pure ()
  IO.println s!"awaitable|scenario=AJ1|payload={probePayload}|\
    unascJoin={outcomeText joinResultText unasc}|\
    errorJoin={outcomeText joinResultText failed}|\
    ascribedJoin={outcomeText joinResultText ascribed}"
  return 0

/-- The result of the mixed channel-or-timer race: either the channel receive's typed result or the
timer's win. -/
inductive Race where
  | msg (r : LeanIn.Task.Sync.RecvResult Nat)
  | timed
  deriving Repr, BEq

/-- The channel wrapper of the race idiom: awaits the channel receive through the un-ascribed typed
spelling and resolves the shared first-wins cell with the received result. -/
async def raceChannelWrapper (c : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (ch : LeanIn.Task.Sync.Channel Nat) (winner : LeanIn.Runtime.RawCell Race) :
    LeanIn.Task.Sync.RecvResult Nat := do
  let r := await (LeanIn.Async.awaitOp push (Channel.recv ch))
  await (LeanIn.Runtime.RawCell.resolve winner (.msg r))
  return r

/-- The timer wrapper of the race idiom: awaits `sleepRaw` on the supplied clock and resolves the shared
first-wins cell with `.timed`. -/
async def raceTimerWrapper (c : Unit) (clock : LeanIn.Runtime.Clock)
    (winner : LeanIn.Runtime.RawCell Race) : Unit := do
  let _tick : Unit := await (LeanIn.Runtime.Io.sleepRaw clock.schedule 1)
  await (LeanIn.Runtime.RawCell.resolve winner .timed)
  return ()

/-- What a raced body observes: the shared first-wins winner and both wrappers' own spawned outcomes,
joined after the race returns (with the post-race send result when one was issued). -/
structure RaceReport where
  winner : Race
  channelOutcome : Except IO.Error (LeanIn.Task.Sync.RecvResult Nat)
  timerOutcome : Except IO.Error Unit
  sendOutcome : Option LeanIn.Task.Sync.SendResult

/-- The racing body for AR1: creates the shared first-wins cell, spawns both wrappers, awaits the winner,
then closes the channel so the still-parked loser recv settles `.closed`, and joins both wrappers'
completion cells. -/
async def raceTimerFirstBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (ch : LeanIn.Task.Sync.Channel Nat) : RaceReport := do
  let winnerCell : LeanIn.Runtime.RawCell Race := await (LeanIn.Runtime.RawCell.new)
  let chanCell := await (raceChannelWrapper.spawn push () push ch winnerCell)
  let timerCell := await (raceTimerWrapper.spawn push () clock winnerCell)
  let winner : Race := await (LeanIn.Runtime.RawCell.await winnerCell)
  LeanIn.Task.Sync.Channel.close ch
  let channelOutcome := await (LeanIn.Runtime.RawCell.await chanCell)
  let timerOutcome := await (LeanIn.Runtime.RawCell.await timerCell)
  return { winner := winner, channelOutcome := channelOutcome
           timerOutcome := timerOutcome, sendOutcome := none }

/-- The racing body for AR2: creates the shared first-wins cell, spawns both wrappers, awaits the winner,
then sends a message to the channel and joins both wrappers' completion cells, so the still-parked loser
recv consumes the message. -/
async def raceLoserConsumesBody (u : Unit) (push : LeanIn.Task.Item → BaseIO Unit)
    (clock : LeanIn.Runtime.Clock) (ch : LeanIn.Task.Sync.Channel Nat) : RaceReport := do
  let winnerCell : LeanIn.Runtime.RawCell Race := await (LeanIn.Runtime.RawCell.new)
  let chanCell := await (raceChannelWrapper.spawn push () push ch winnerCell)
  let timerCell := await (raceTimerWrapper.spawn push () clock winnerCell)
  let winner : Race := await (LeanIn.Runtime.RawCell.await winnerCell)
  let sent := await (LeanIn.Async.awaitOp push (Channel.send ch probePayload))
  let channelOutcome := await (LeanIn.Runtime.RawCell.await chanCell)
  let timerOutcome := await (LeanIn.Runtime.RawCell.await timerCell)
  return { winner := winner, channelOutcome := channelOutcome
           timerOutcome := timerOutcome, sendOutcome := some sent }

/-- Render a race winner as the probe record's outcome text. -/
private def raceText : Race → String
  | .timed => "timed"
  | .msg r => s!"msg:{recvResultText r}"

/-- Render a channel wrapper's joined outcome as the probe record's outcome text. -/
private def raceChannelOutcomeText : Except IO.Error (LeanIn.Task.Sync.RecvResult Nat) → String
  | .ok r => s!"ok:{recvResultText r}"
  | .error _ => "error"

/-- Render the timer wrapper's joined outcome as the probe record's outcome text. -/
private def raceTimerOutcomeText : Except IO.Error Unit → String
  | .ok () => "ok:unit"
  | .error _ => "error"

/-- Render the optional post-race send result as the probe record's outcome text. -/
private def raceSendOutcomeText : Option LeanIn.Task.Sync.SendResult → String
  | none => "none"
  | some s => sendResultText s

/-- Drive a racing body against a fresh single-carrier executor, harness clock and capacity-one channel. -/
private def runRaceProbe
    (machine : Unit → (LeanIn.Task.Item → BaseIO Unit) → LeanIn.Runtime.Clock →
      LeanIn.Task.Sync.Channel Nat → LeanIn.Task.EAsync IO.Error RaceReport) :
    IO (Except IO.Error RaceReport) := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let push := Runtime.sharedPush e
  Runtime.runVirtual hc e (machine () push clock ch)

/-- **AR1** — the mixed channel-or-timer race probe: the timer wins before any message, the body records
the winner, and a foreign close settles the loser wrapper's parked receive `.closed` in its own joined
outcome. -/
private def runAr1 : IO UInt32 := do
  match ← runRaceProbe raceTimerFirstBody with
  | .ok r =>
    IO.println s!"awaitable|scenario=AR1|payload={probePayload}|\
      winner={raceText r.winner}|\
      timerWrapper={raceTimerOutcomeText r.timerOutcome}|\
      channelWrapper={raceChannelOutcomeText r.channelOutcome}"
  | .error err =>
    IO.eprintln s!"awaitcontrols: AR1 race failed: {err}"
    IO.println s!"awaitable|scenario=AR1|payload={probePayload}|winner=error|\
      timerWrapper=error|channelWrapper=error"
  return 0

/-- **AR2** — the raced-loser consumption probe: the timer wins, a message is sent afterwards, the
winner is unchanged, and the loser wrapper's joined outcome shows it consumed the message while the
timer wrapper's own outcome stays its win. -/
private def runAr2 : IO UInt32 := do
  match ← runRaceProbe raceLoserConsumesBody with
  | .ok r =>
    IO.println s!"awaitable|scenario=AR2|payload={probePayload}|\
      winner={raceText r.winner}|\
      send={raceSendOutcomeText r.sendOutcome}|\
      timerWrapper={raceTimerOutcomeText r.timerOutcome}|\
      channelWrapper={raceChannelOutcomeText r.channelOutcome}"
  | .error err =>
    IO.eprintln s!"awaitcontrols: AR2 race failed: {err}"
    IO.println s!"awaitable|scenario=AR2|payload={probePayload}|winner=error|\
      send=error|timerWrapper=error|channelWrapper=error"
  return 0

/-- **AC2** — the typed channel send probe: the un-ascribed send, the ascribed control, and the typed
receive side, all driven through the public executor entry point. -/
private def runAc2 : IO UInt32 := do
  let unasc ← runSendProbe ac2SendUnasc
  let ascribed ← runSendProbe ac2SendAscribed
  let received ← runRecvProbe ac2RecvTyped probePayload
  match unasc, ascribed, received with
  | .error err, _, _ => IO.eprintln s!"awaitcontrols: AC2 un-ascribed send failed: {err}"
  | _, .error err, _ => IO.eprintln s!"awaitcontrols: AC2 ascribed send failed: {err}"
  | _, _, .error err => IO.eprintln s!"awaitcontrols: AC2 typed receive failed: {err}"
  | _, _, _ => pure ()
  IO.println s!"awaitable|scenario=AC2|payload={probePayload}|\
    unascSend={outcomeText sendResultText unasc}|\
    ascribedSend={outcomeText sendResultText ascribed}|\
    typedRecv={outcomeText recvResultText received}"
  return 0

/-- Run one awaitable probe mode. -/
public def runAwaitControls (args : List String) : IO UInt32 := do
  match args with
  | "--chan-recv-typed" :: _ => runAc1
  | "--chan-send-typed" :: _ => runAc2
  | "--spawn-join-typed" :: _ => runAj1
  | "--race-timer-first" :: _ => runAr1
  | "--race-loser-consumes" :: _ => runAr2
  | _ =>
    IO.eprintln "awaitcontrols: expected --chan-recv-typed, --chan-send-typed, --spawn-join-typed, \
      --race-timer-first, or --race-loser-consumes"
    return 2

end LeanIn.Test

end
