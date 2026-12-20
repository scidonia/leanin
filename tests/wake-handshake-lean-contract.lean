module

import LeanIn

/-!
# Lean delivery wake contract caller

A standalone LeanIn caller compiled and linked by `tests/wake-handshake-lean-contract.sh`.
`WH4` drives the owner-loop delivery and foreign parked-wake branches over a real carrier loop and
prints one `record:wakelean|case=WH4|branch=owner|...` and one
`record:wakelean|case=WH4|branch=foreign|...` line for the shell fixture to assert. `WH5` exercises
concurrent carrier-loop register/wake/shutdown cycles and prints one `record:wakelean|case=WH5|...`
line. The shell fixture owns the assertions.
-/

namespace WakeHandshakeLeanContract

@[extern "wh4_ctx_async"] opaque wh4CtxAsync (handle : UInt64) : IO UInt64
@[extern "wh4_ctx_loop"] opaque wh4CtxLoop (handle : UInt64) : IO UInt64
@[extern "wh4_obs_begin"] opaque wh4ObsBegin (win : UInt32) (targetCtx : UInt64)
    (targetAsync : UInt64) : IO Unit
@[extern "wh4_obs_end"] opaque wh4ObsEnd : IO Unit
@[extern "wh4_obs_wheel_count"] opaque wh4ObsWheelCount : IO UInt64
@[extern "wh4_obs_wheel_ctx"] opaque wh4ObsWheelCtx : IO UInt64
@[extern "wh4_obs_wheel_other"] opaque wh4ObsWheelOther : IO UInt64
@[extern "wh4_obs_async_count"] opaque wh4ObsAsyncCount : IO UInt64
@[extern "wh4_obs_async_target"] opaque wh4ObsAsyncTarget : IO UInt64
@[extern "wh4_obs_async_other"] opaque wh4ObsAsyncOther : IO UInt64
@[extern "wh4_obs_wake_seq"] opaque wh4ObsWakeSeq : IO UInt64
@[extern "wh4_gate_arm"] opaque wh4GateArm (ctx : UInt64) : IO UInt32
@[extern "wh4_gate_armed"] opaque wh4GateArmed : IO UInt32
@[extern "wh4_gate_wait_entered"] opaque wh4GateWaitEntered : IO UInt32
@[extern "wh4_gate_entered"] opaque wh4GateEntered : IO UInt32
@[extern "wh4_gate_mode"] opaque wh4GateMode : IO UInt32
@[extern "wh4_gate_release"] opaque wh4GateRelease : IO UInt64
@[extern "wh4_mark"] opaque wh4Mark : IO UInt64

private def oneLine (text : String) : String :=
  ((text.replace "|" "/").replace "\n" " ").replace "\r" " "

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def optNatText : Option Nat → String
  | some n => toString n
  | none => "none"

private structure RunRec where
  ownerPushTid : Option Nat := none
  ownerResumeTid : Option Nat := none
  ownerResult : String := "none"
  ownerDone : Bool := false
  foreignPushTid : Option Nat := none
  foreignQueue : List LeanIn.Task.Item := []
  foreignContTid : Option Nat := none
  foreignContValue : String := "none"
  foreignContSeq : UInt64 := 0

private structure ForeignObs where
  ftid : Nat
  parkedEntry : UInt32
  parkedMode : UInt32
  deliverResult : String
  wheelCount : UInt64
  wheelCtx : UInt64
  wheelOther : UInt64
  asyncCount : UInt64
  asyncTarget : UInt64
  asyncOther : UInt64
  wakeSeq : UInt64
  releaseSeq : UInt64

private def connectAndAccept (listener : LeanIn.Runtime.Listener)
    (addr : Std.Net.SocketAddress) :
    LeanIn.Task.Async
      (Except IO.Error LeanIn.Runtime.Conn × Except IO.Error LeanIn.Runtime.Conn) := do
  let peer ← LeanIn.Runtime.Io.connect addr 10000
  let accepted ← LeanIn.Runtime.Io.accept listener
  pure (accepted, peer)

private def runWH4Body (lp : LeanIn.Runtime.Io.CarrierLoop) : IO Unit := do
  let ownerTid := (← IO.getTID).toNat
  let loopHandle := lp.nativeHandle
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let listener ← LeanIn.Runtime.startGroupListener (LeanIn.Runtime.loopback 0) true
  let route ← LeanIn.Runtime.Listener.routeOf listener
  if route == .handoff then
    LeanIn.Runtime.Io.Listener.armAccept listener
  let address ← LeanIn.Runtime.Listener.sockName listener
  let setupOut ← LeanIn.Runtime.runOn lp e (connectAndAccept listener address)
  let accepted ← match setupOut.1 with
    | .ok c => pure c
    | .error err => throw (IO.userError s!"accept: {toString err}")
  let _peer ← match setupOut.2 with
    | .ok c => pure c
    | .error err => throw (IO.userError s!"connect: {toString err}")

  let connPinned ← LeanIn.Runtime.Conn.pinsOwner? accepted
  let acceptedLoop? ← LeanIn.Runtime.Conn.acceptedLoopId? accepted
  let connCtx? ← LeanIn.Runtime.Conn.nativeContext? accepted
  let connCtx := connCtx?.getD 0
  let connAsync ← wh4CtxAsync connCtx
  let acceptedLoopText := optNatText acceptedLoop?

  let rec ← Std.Mutex.new
    ({ ownerPushTid := none, ownerResumeTid := none, ownerResult := "none", ownerDone := false,
       foreignPushTid := none, foreignQueue := ([] : List LeanIn.Task.Item),
       foreignContTid := none, foreignContValue := "none", foreignContSeq := 0 } : RunRec)

  let ownerPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let tid := (← IO.getTID).toNat
    rec.atomically do
      let s ← get
      set { s with ownerPushTid := some tid }
    let _ ← EIO.toBaseIO (LeanIn.Task.Item.fire it)
    pure ()
  let ownerResume : Except IO.Error Unit → IO Unit := fun r => do
    let tid := (← IO.getTID).toNat
    let result := match r with
      | .ok () => "ok"
      | .error _ => "error"
    rec.atomically do
      let s ← get
      set { s with ownerResumeTid := some tid, ownerResult := result, ownerDone := true }
  let foreignPush : LeanIn.Task.Item → BaseIO Unit := fun it => do
    let tid := (← IO.getTID).toNat
    rec.atomically do
      let s ← get
      set { s with foreignPushTid := some tid, foreignQueue := s.foreignQueue ++ [it] }
  let foreignK : String → IO Unit := fun v => do
    let tid := (← IO.getTID).toNat
    let seq ← wh4Mark
    rec.atomically do
      let s ← get
      set { s with foreignContTid := some tid, foreignContValue := oneLine v, foreignContSeq := seq }

  LeanIn.Runtime.Conn.setDelivery accepted ownerPush foreignPush

  -- Owner branch: the native write completion runs on T's loop thread.
  let payload := "wh4-owner-payload".toUTF8
  LeanIn.Runtime.Io.sendRaw accepted payload ownerResume
  wh4ObsBegin 1 connCtx connAsync
  let mut ownerDone := false
  while !ownerDone do
    let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp false
    ownerDone ← rec.atomically do pure (← get).ownerDone
  wh4ObsEnd
  let ownerWheelCount ← wh4ObsWheelCount
  let ownerWheelOther ← wh4ObsWheelOther
  let ownerAsyncCount ← wh4ObsAsyncCount
  let ownerAsyncOther ← wh4ObsAsyncOther
  let ownerSnap ← rec.atomically do pure (← get)
  let ownerPushText := optNatText ownerSnap.ownerPushTid
  let ownerResumeText := optNatText ownerSnap.ownerResumeTid
  let connPinnedText := if connPinned then "1" else "0"
  say (s!"record:wakelean|case=WH4|branch=owner|owner_tid={ownerTid}" ++
    s!"|loop_handle={loopHandle}|conn_pinned={connPinnedText}" ++
    s!"|conn_ctx={connCtx}|conn_async={connAsync}|accepted_loop={acceptedLoopText}" ++
    s!"|owner_push_tid={ownerPushText}|owner_resume_tid={ownerResumeText}" ++
    s!"|owner_result={ownerSnap.ownerResult}" ++
    s!"|owner_wheel_wake_count={ownerWheelCount}" ++
    s!"|owner_wheel_wake_other_ctx={ownerWheelOther}" ++
    s!"|owner_async_send_count={ownerAsyncCount}" ++
    s!"|owner_async_send_other={ownerAsyncOther}|done=1")

  -- Foreign branch: F delivers while T's loop is held at the parked UV_RUN_ONCE gate.
  let stagedValue := "wh4-staged-value"
  let arm ← wh4GateArm loopHandle
  unless arm == 1 do
    throw (IO.userError "the observer could not arm the parked gate for the loop")
  let foreignTask ← IO.asTask (do
    let ftid := (← IO.getTID).toNat
    let _ ← wh4GateWaitEntered
    let parkedEntry ← wh4GateEntered
    let parkedMode ← wh4GateMode
    wh4ObsBegin 2 connCtx connAsync
    let deliverResult ← try
        LeanIn.Runtime.Conn.deliverOnOwner accepted foreignK stagedValue
        pure "ok"
      catch e =>
        pure s!"error:{oneLine (toString e)}"
    let wheelCount ← wh4ObsWheelCount
    let wheelCtx ← wh4ObsWheelCtx
    let wheelOther ← wh4ObsWheelOther
    let asyncCount ← wh4ObsAsyncCount
    let asyncTarget ← wh4ObsAsyncTarget
    let asyncOther ← wh4ObsAsyncOther
    let wakeSeq ← wh4ObsWakeSeq
    wh4ObsEnd
    let releaseSeq ← wh4GateRelease
    pure ({ ftid := ftid, parkedEntry := parkedEntry, parkedMode := parkedMode,
            deliverResult := deliverResult, wheelCount := wheelCount, wheelCtx := wheelCtx,
            wheelOther := wheelOther, asyncCount := asyncCount, asyncTarget := asyncTarget,
            asyncOther := asyncOther, wakeSeq := wakeSeq, releaseSeq := releaseSeq } : ForeignObs))
    _root_.Task.Priority.dedicated
  let mut armed ← wh4GateArmed
  while armed == 1 do
    let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp false
    armed ← wh4GateArmed
  let foreignObs ← match ← IO.wait foreignTask with
    | .ok obs => pure obs
    | .error e => throw (IO.userError s!"the foreign caller failed: {toString e}")
  let items ← rec.atomically do pure (← get).foreignQueue
  for it in items do
    LeanIn.Task.Item.fire it
  let foreignSnap ← rec.atomically do pure (← get)
  let foreignPushText := optNatText foreignSnap.foreignPushTid
  let foreignContTidText := optNatText foreignSnap.foreignContTid
  say (s!"record:wakelean|case=WH4|branch=foreign|owner_tid={ownerTid}" ++
    s!"|foreign_tid={foreignObs.ftid}|owner_conn_ctx={connCtx}" ++
    s!"|owner_conn_async={connAsync}|foreign_push_tid={foreignPushText}" ++
    s!"|foreign_deliver_result={foreignObs.deliverResult}" ++
    s!"|foreign_parked_entry={foreignObs.parkedEntry}" ++
    s!"|foreign_parked_mode={foreignObs.parkedMode}" ++
    s!"|foreign_wheel_wake_count={foreignObs.wheelCount}" ++
    s!"|foreign_wheel_wake_ctx={foreignObs.wheelCtx}" ++
    s!"|foreign_wheel_wake_other_ctx={foreignObs.wheelOther}" ++
    s!"|foreign_async_send_count={foreignObs.asyncCount}" ++
    s!"|foreign_async_send_target={foreignObs.asyncTarget}" ++
    s!"|foreign_async_send_other={foreignObs.asyncOther}" ++
    s!"|foreign_continuation_tid={foreignContTidText}" ++
    s!"|foreign_continuation_value={foreignSnap.foreignContValue}" ++
    s!"|foreign_wake_seq={foreignObs.wakeSeq}" ++
    s!"|foreign_release_seq={foreignObs.releaseSeq}" ++
    s!"|foreign_continuation_seq={foreignSnap.foreignContSeq}|done=1")

private def runWH4 : IO UInt32 := do
  try
    LeanIn.Runtime.withCarrierLoop fun lp => runWH4Body lp
    pure 0
  catch e =>
    say s!"record:wakelean|case=WH4|setupError={oneLine (toString e)}"
    pure 2

private structure StressState where
  entered : Nat := 0
  acked : Nat := 0
  completed : Nat := 0
  wakes : Nat := 0
  finishedOwners : Nat := 0
  failures : List String := []

private def stressWait (m : Std.Mutex StressState) (cv : Std.Condvar)
    (want : StressState → Bool) : IO StressState :=
  m.atomicallyOnce cv
    (pred := do return (want (← get)))
    (k := do return (← get))

private def wh5OwnerTask (m : Std.Mutex StressState) (cv : Std.Condvar)
    (cycles : Nat) : IO Unit := do
  for _ in [0:cycles] do
    let mut lp? : Option LeanIn.Runtime.Io.CarrierLoop := none
    try
      let lp ← LeanIn.Runtime.Io.CarrierLoop.new
      lp? := some lp
      LeanIn.Runtime.Io.CarrierLoop.bootstrap lp
      LeanIn.Runtime.Io.registerCarrierLoop lp
      let ticket ← m.atomically do
        let s ← get
        let entered := s.entered + 1
        set { s with entered := entered }
        cv.notifyAll
        pure entered
      let _ ← stressWait m cv (fun s => s.acked >= ticket)
      let _ ← LeanIn.Runtime.Io.CarrierLoop.driveOnce lp false
      LeanIn.Runtime.Io.CarrierLoop.shutdownAndFree lp
      lp? := none
      m.atomically do
        let s ← get
        set { s with completed := s.completed + 1 }
        cv.notifyAll
    catch e =>
      match lp? with
      | some lp => (try LeanIn.Runtime.Io.CarrierLoop.shutdownAndFree lp catch _ => pure ())
      | none => pure ()
      m.atomically do
        let s ← get
        set { s with failures := s.failures ++ [oneLine (toString e)] }
        cv.notifyAll
  m.atomically do
    let s ← get
    set { s with finishedOwners := s.finishedOwners + 1 }
    cv.notifyAll

private def wh5Waker (m : Std.Mutex StressState) (cv : Std.Condvar)
    (owners total perTicket : Nat) : IO Unit := do
  let mut done := false
  while !done do
    let st ← stressWait m cv (fun s => s.entered > s.acked || s.finishedOwners >= owners)
    if st.acked >= total || st.entered <= st.acked then
      done := true
    else
      for _ in [0:perTicket] do
        LeanIn.Runtime.Io.wakeCarrierLoops
      m.atomically do
        let s ← get
        set { s with acked := s.acked + 1, wakes := s.wakes + perTicket }
        cv.notifyAll

private def runWH5 : IO UInt32 := do
  try
    let owners := 3
    let cycles := 3
    let perTicket := 4
    let total := owners * cycles
    let m ← Std.Mutex.new ({} : StressState)
    let cv ← Std.Condvar.new
    let mut ownerTasks : List (Task (Except IO.Error Unit)) := []
    for _ in [0:owners] do
      let h ← IO.asTask (wh5OwnerTask m cv cycles) _root_.Task.Priority.dedicated
      ownerTasks := ownerTasks ++ [h]
    let wakeTask ← IO.asTask (wh5Waker m cv owners total perTicket)
      _root_.Task.Priority.dedicated
    let mut taskFailures := 0
    for h in ownerTasks ++ [wakeTask] do
      match ← IO.wait h with
      | .ok () => pure ()
      | .error e =>
          taskFailures := taskFailures + 1
          m.atomically do
            let s ← get
            set { s with failures := s.failures ++ ["task:" ++ oneLine (toString e)] }
            cv.notifyAll
    let s ← m.atomically do pure (← get)
    let failureText :=
      if s.failures.isEmpty then "none"
      else oneLine (String.intercalate ";" s.failures)
    say (s!"record:wakelean|case=WH5|owners={owners}|cycles={cycles}|perTicket={perTicket}" ++
      s!"|expectedCompleted={total}|completed={s.completed}" ++
      s!"|expectedWakes={total * perTicket}|wakes={s.wakes}" ++
      s!"|taskFailures={taskFailures}|failureCount={s.failures.length}" ++
      s!"|failureText={failureText}|done=1")
    pure 0
  catch e =>
    say s!"record:wakelean|case=WH5|setupError={oneLine (toString e)}"
    pure 2

end WakeHandshakeLeanContract

open WakeHandshakeLeanContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["WH4"] => runWH4
  | ["WH5"] => runWH5
  | _ =>
      IO.eprintln s!"usage: wakeHandshakeLean WH4|WH5, got {args}"
      pure 2
