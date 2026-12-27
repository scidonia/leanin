module

import LeanIn
import LeanIn.Runtime.Io

/-!
# Cross-carrier IoSource wake contract caller

A standalone public-API LeanIn caller compiled and linked by `tests/iowake-multicarrier-contract.sh`.
`main` dispatches the fixture's scenario modes `IW1`, `IW2` and `IW3`. Each scenario enters
`Runtime.runCarriers e 2`, registers a source on worker 0, launches an off-carrier controller with
`IO.asTask ... Task.Priority.dedicated`, observes worker 0 parked through public
`Sched.Executor.carrierSnapshots`, then releases a worker-1 root that submits the source operation and
prints one `record:iowakemulti|case=IW<n>|...|done=1` line. The shell fixture owns all assertions.
-/

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.Io

namespace IoWakeMultiCarrierContract

private def oneLine (text : String) : String :=
  (text.replace "|" "/").replace "\n" " "

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def sayStderr (line : String) : IO Unit := do
  IO.eprintln line
  (← IO.getStderr).flush

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def hexField (b : ByteArray) : String :=
  if b.isEmpty then "none" else hexBytes b

private def ioKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def ioMessage : IO.Error → String
  | .userError m => oneLine m
  | other => oneLine (toString other)

private def ioOutcomeName {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error e => "error:" ++ ioKind e

private def ioErrorName (e : IO.Error) : String := "error:" ++ ioKind e

private def readyReadableOf : Except IO.Error IoReady → String
  | .ok r => yesNo r.readable
  | .error _ => "none"

private def readyWritableOf : Except IO.Error IoReady → String
  | .ok r => yesNo r.writable
  | .error _ => "none"

private def bytesOfOption {ε : Type} : Except ε (Option ByteArray) → ByteArray
  | .ok (some b) => b
  | _ => ByteArray.empty

private def acceptedOf {ε : Type} : Except ε Nat → Nat
  | .ok n => n
  | .error _ => 0

private def ioA {α : Type} (act : IO α) : Task.Async α := Task.Async.ofIO act

private def tidNat : IO Nat := do
  return (← IO.getTID).toNat

private def writeMarkerIO (dir name : String) : IO Unit := do
  IO.FS.writeFile ⟨dir ++ "/" ++ name⟩ "1\n"

private def loadFlag (flag : AtomicUInt64) : IO Nat := do
  return (← AtomicUInt64.loadAcquire flag).toNat

private def storeFlag (flag : AtomicUInt64) : IO Unit := do
  AtomicUInt64.storeRelease flag 1
  pure ()

private def storeValue (flag : AtomicUInt64) (n : Nat) : IO Unit := do
  AtomicUInt64.storeRelease flag n.toUInt64
  pure ()

private def awaitFlag (flag : AtomicUInt64) : IO Unit := do
  let mut v ← loadFlag flag
  while v == 0 do
    v ← loadFlag flag
  pure ()

private def awaitAtLeast (flag : AtomicUInt64) (want : Nat) : IO Unit := do
  let mut v ← loadFlag flag
  while v < want do
    v ← loadFlag flag
  pure ()

private def spinFlagAsync (flag : AtomicUInt64) : Task.Async Unit :=
  ioA do
    let mut v ← loadFlag flag
    while v == 0 do
      v ← loadFlag flag
    pure ()

private def spinGateAsync (flag : AtomicUInt64) (want : Nat) : Task.Async Unit :=
  ioA do
    let mut v ← loadFlag flag
    while v < want do
      v ← loadFlag flag
    pure ()

private structure State where
  targetSource : Option IoSource := none
  targetPipeSource : Option IoSource := none
  controlSubmitTid : Nat := 0
  targetSubmitTid : Nat := 0
  controlReadyOutcome : String := "none"
  controlReadyReadable : String := "no"
  controlReadOutcome : String := "none"
  controlReadHex : String := "none"
  controlReadLen : Nat := 0
  controlCloseOutcome : String := "none"
  targetReadyOutcome : String := "none"
  targetReadyReadable : String := "no"
  targetReadyWritable : String := "no"
  targetReadOutcome : String := "none"
  targetReadHex : String := "none"
  targetReadLen : Nat := 0
  targetCloseOutcome : String := "none"
  controlWriteOutcome : String := "none"
  controlWriteAccepted : Nat := 0
  controlWriteHex : String := "none"
  controlWriteLen : Nat := 0
  targetWriteOutcome : String := "none"
  targetWriteAccepted : Nat := 0
  targetWriteHex : String := "none"
  targetWriteLen : Nat := 0
  waitReadySubmitUnparkDelta : Nat := 0
  readSubmitUnparkDelta : Nat := 0
  writeSubmitUnparkDelta : Nat := 0
  waitReadyResumeCount : Nat := 0
  readResumeCount : Nat := 0
  writeResumeCount : Nat := 0
  closeOutcome : String := "none"
  readOutcome : String := "none"
  readHex : String := "none"
  readLen : Nat := 0
  ownerParkBefore : Nat := 0
  ownerUnparkBefore : Nat := 0
  ownerPinnedBefore : Nat := 0
  controllerError : Option String := none
deriving Inhabited

private structure Shared where
  state : Std.Mutex State
  controlDone : AtomicUInt64
  registered : AtomicUInt64
  bReady : AtomicUInt64
  release : AtomicUInt64
  targetDone : AtomicUInt64
  gate : AtomicUInt64
  ack : AtomicUInt64

private def newShared : IO Shared := do
  let state ← Std.Mutex.new (default : State)
  let controlDone ← AtomicUInt64.new 0
  let registered ← AtomicUInt64.new 0
  let bReady ← AtomicUInt64.new 0
  let release ← AtomicUInt64.new 0
  let targetDone ← AtomicUInt64.new 0
  let gate ← AtomicUInt64.new 0
  let ack ← AtomicUInt64.new 0
  pure { state, controlDone, registered, bReady, release, targetDone, gate, ack }

private def updateState (shared : Shared) (f : State → State) : IO Unit := do
  shared.state.atomically do
    let s ← get
    set (f s)

private def getState (shared : Shared) : IO State :=
  shared.state.atomically do pure (← get)

private def awaitJoinAsync {α : Type} (j : Task.Join α) : Task.Async α :=
  ⟨fun k ctx => do
    match ← Task.Join.value? j with
    | some v => k v ctx
    | none => Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private def worker0Row (e : Runtime.Executor 256) : IO LeanIn.Sched.CarrierSnapshot := do
  let rows ← LeanIn.Sched.Executor.carrierSnapshots e
  match rows.find? (fun r => r.workerIndex == 0) with
  | none => throw (IO.userError "carrierSnapshots has no row for worker 0")
  | some r => pure r

private def waitOwnerParked (e : Runtime.Executor 256) : IO (Nat × Nat × Nat) := do
  let mut r ← worker0Row e
  while r.parkCount <= r.unparkCount || r.queueDepth != 0 || r.pinnedDepth != 0 do
    r ← worker0Row e
  pure (r.parkCount, r.unparkCount, r.pinnedDepth)

private def waitUnparkAbove (e : Runtime.Executor 256) (baseline : Nat) : IO Nat := do
  let mut r ← worker0Row e
  while r.unparkCount <= baseline do
    r ← worker0Row e
  pure r.unparkCount

private def scheduleOn (e : Runtime.Executor 256) (worker : Nat) (body : Task.Async Unit) :
    IO Unit := do
  match ← Runtime.Spawn.spawnOn e worker body with
  | .ok _ => pure ()
  | .error _ => throw (IO.userError s!"Runtime.Spawn.spawnOn e {worker} was refused")

private def registerTargetBody (shared : Shared) (targetFd : Nat) : Task.Async Unit := do
  let adoptR ← IoSource.adopt targetFd
  match adoptR with
  | .ok s =>
      ioA (updateState shared fun st => { st with targetSource := some s })
  | .error _ =>
      ioA (updateState shared fun st => { st with targetSource := none })
  ioA (storeFlag shared.registered)

private def registerIW3TargetBody (shared : Shared) (targetFd pipeFd : Nat) :
    Task.Async Unit := do
  let sockR ← IoSource.adopt targetFd
  let pipeR ← IoSource.adopt pipeFd
  ioA (updateState shared fun st => { st with
    targetSource := (match sockR with | .ok s => some s | .error _ => none)
    targetPipeSource := (match pipeR with | .ok p => some p | .error _ => none) })
  ioA (storeFlag shared.registered)

private def recordControlSubmit (shared : Shared) (tid : Nat) : IO Unit := do
  updateState shared fun st => { st with controlSubmitTid := tid }

private def recordTargetSubmit (shared : Shared) (tid : Nat) : IO Unit := do
  updateState shared fun st => { st with targetSubmitTid := tid }

/-! ## IW1 — cross-carrier waitReady/read/close, owner-pinned control -/

private def iw1ControlBody (shared : Shared) (controlFd : Nat) : Task.Async Unit := do
  let adoptR ← IoSource.adopt controlFd
  match adoptR with
  | .error e =>
      ioA (updateState shared fun st => { st with
        controlReadyOutcome := ioErrorName e
        controlReadyReadable := "no"
        controlReadOutcome := "none"
        controlReadHex := "none"
        controlReadLen := 0
        controlCloseOutcome := "none" })
  | .ok s =>
      let tid ← ioA tidNat
      ioA (recordControlSubmit shared tid)
      let readyR ← IoSource.waitReady s true false
      let readR ← IoSource.read s 16
      let readB := bytesOfOption readR
      let closeR ← IoSource.close s
      ioA (updateState shared fun st => { st with
        controlReadyOutcome := ioOutcomeName readyR
        controlReadyReadable := readyReadableOf readyR
        controlReadOutcome := ioOutcomeName readR
        controlReadHex := hexField readB
        controlReadLen := readB.size
        controlCloseOutcome := ioOutcomeName closeR })
  ioA (storeFlag shared.controlDone)

private def iw1TargetBody (shared : Shared) : Task.Async Unit := do
  let tid ← ioA tidNat
  ioA (recordTargetSubmit shared tid)
  ioA (storeFlag shared.bReady)
  spinFlagAsync shared.release
  let stNow ← ioA (getState shared)
  let sOpt := stNow.targetSource
  match sOpt with
  | none =>
      ioA (updateState shared fun st => { st with
        targetReadyOutcome := "error:other"
        targetReadyReadable := "none"
        targetReadyWritable := "none"
        targetReadOutcome := "none"
        targetReadHex := "none"
        targetReadLen := 0
        targetCloseOutcome := "none" })
  | some s =>
      let readyR ← IoSource.waitReady s true false
      let readR ← IoSource.read s 16
      let readB := bytesOfOption readR
      let closeR ← IoSource.close s
      ioA (updateState shared fun st => { st with
        targetReadyOutcome := ioOutcomeName readyR
        targetReadyReadable := readyReadableOf readyR
        targetReadyWritable := readyWritableOf readyR
        targetReadOutcome := ioOutcomeName readR
        targetReadHex := hexField readB
        targetReadLen := readB.size
        targetCloseOutcome := ioOutcomeName closeR })
  ioA (storeFlag shared.targetDone)

private def iw1Controller (e : Runtime.Executor 256) (shared : Shared)
    (controlFd targetFd : Nat) (done : Task.Join Unit) : IO Unit := do
  scheduleOn e 0 (iw1ControlBody shared controlFd)
  awaitFlag shared.controlDone
  scheduleOn e 0 (registerTargetBody shared targetFd)
  awaitFlag shared.registered
  scheduleOn e 1 (iw1TargetBody shared)
  awaitFlag shared.bReady
  let (park, unpark, pinned) ← waitOwnerParked e
  updateState shared fun st => { st with
    ownerParkBefore := park
    ownerUnparkBefore := unpark
    ownerPinnedBefore := pinned }
  storeFlag shared.release
  awaitFlag shared.targetDone
  let _ ← Task.Join.resolveFirst? done (Runtime.sharedPush e) ()
  pure ()

/-! ## IW2 — cross-carrier write/close, owner-pinned write/close control -/

private def iw2ControlOut : ByteArray := "iw2-ctl".toUTF8
private def iw2TargetOut : ByteArray := "iw2-tgt".toUTF8

private def iw2ControlBody (shared : Shared) (controlFd : Nat) : Task.Async Unit := do
  let adoptR ← IoSource.adopt controlFd
  match adoptR with
  | .error e =>
      ioA (updateState shared fun st => { st with
        controlWriteOutcome := ioErrorName e
        controlWriteAccepted := 0
        controlWriteHex := "none"
        controlWriteLen := 0
        controlCloseOutcome := "none" })
  | .ok s =>
      let tid ← ioA tidNat
      ioA (recordControlSubmit shared tid)
      let writeR ← IoSource.write s iw2ControlOut
      let closeR ← IoSource.close s
      ioA (updateState shared fun st => { st with
        controlWriteOutcome := ioOutcomeName writeR
        controlWriteAccepted := acceptedOf writeR
        controlWriteHex := hexBytes iw2ControlOut
        controlWriteLen := iw2ControlOut.size
        controlCloseOutcome := ioOutcomeName closeR })
  ioA (storeFlag shared.controlDone)

private def iw2TargetBody (shared : Shared) : Task.Async Unit := do
  let tid ← ioA tidNat
  ioA (recordTargetSubmit shared tid)
  ioA (storeFlag shared.bReady)
  spinFlagAsync shared.release
  let stNow ← ioA (getState shared)
  let sOpt := stNow.targetSource
  match sOpt with
  | none =>
      ioA (updateState shared fun st => { st with
        targetWriteOutcome := "error:other"
        targetWriteAccepted := 0
        targetWriteHex := "none"
        targetWriteLen := 0
        targetCloseOutcome := "none" })
  | some s =>
      let writeR ← IoSource.write s iw2TargetOut
      let closeR ← IoSource.close s
      ioA (updateState shared fun st => { st with
        targetWriteOutcome := ioOutcomeName writeR
        targetWriteAccepted := acceptedOf writeR
        targetWriteHex := hexBytes iw2TargetOut
        targetWriteLen := iw2TargetOut.size
        targetCloseOutcome := ioOutcomeName closeR })
  ioA (storeFlag shared.targetDone)

private def iw2Controller (e : Runtime.Executor 256) (shared : Shared)
    (controlFd targetFd : Nat) (done : Task.Join Unit) : IO Unit := do
  scheduleOn e 0 (iw2ControlBody shared controlFd)
  awaitFlag shared.controlDone
  scheduleOn e 0 (registerTargetBody shared targetFd)
  awaitFlag shared.registered
  scheduleOn e 1 (iw2TargetBody shared)
  awaitFlag shared.bReady
  let (park, unpark, pinned) ← waitOwnerParked e
  updateState shared fun st => { st with
    ownerParkBefore := park
    ownerUnparkBefore := unpark
    ownerPinnedBefore := pinned }
  storeFlag shared.release
  awaitFlag shared.targetDone
  let _ ← Task.Join.resolveFirst? done (Runtime.sharedPush e) ()
  pure ()

/-! ## IW3 — cross-carrier CPS withdrawal/cancel submissions and returned actions -/

private def iw3TargetBody (shared : Shared) (dir : String) : Task.Async Unit := do
  let tid ← ioA tidNat
  ioA (recordTargetSubmit shared tid)
  ioA (storeFlag shared.bReady)
  spinGateAsync shared.gate 1
  let stNow ← ioA (getState shared)
  match stNow.targetSource, stNow.targetPipeSource with
  | some s, some pipeS =>
      let wCount ← ioA (Std.Mutex.new (0 : Nat))
      let rCount ← ioA (Std.Mutex.new (0 : Nat))
      let wrCount ← ioA (Std.Mutex.new (0 : Nat))
      let cbW : Except IO.Error IoReady → IO Unit := fun _ => do
        wCount.atomically do modify (fun n => n + 1)
      let cbR : Except IO.Error (Option ByteArray) → IO Unit := fun _ => do
        rCount.atomically do modify (fun n => n + 1)
      let cbWr : Except IO.Error Nat → IO Unit := fun _ => do
        wrCount.atomically do modify (fun n => n + 1)
      let wdW ← ioA (IoSource.waitReadyWithdrawable s true false cbW)
      ioA (storeValue shared.ack 1)
      spinGateAsync shared.gate 2
      ioA wdW
      ioA (storeValue shared.ack 2)
      spinGateAsync shared.gate 3
      let wdR ← ioA (IoSource.readWithdrawable s 16 cbR)
      ioA (storeValue shared.ack 3)
      spinGateAsync shared.gate 4
      ioA wdR
      ioA (storeValue shared.ack 4)
      spinGateAsync shared.gate 5
      let pipePayload := "iw3-pipe".toUTF8
      let wdWr ← ioA (IoSource.writeWithdrawable pipeS pipePayload cbWr)
      ioA (storeValue shared.ack 5)
      spinGateAsync shared.gate 6
      ioA wdWr
      ioA (storeValue shared.ack 6)
      ioA (writeMarkerIO dir "iw3_withdrawn")
      let readR ← IoSource.read s 16
      let readB := bytesOfOption readR
      let closeR ← IoSource.close s
      let closePipeR ← IoSource.close pipeS
      let closeOutcome :=
        match closeR, closePipeR with
        | .ok (), .ok () => "ok"
        | .error e, _ => ioErrorName e
        | .ok (), .error e => ioErrorName e
      let wc ← ioA (wCount.atomically do pure (← get))
      let rc ← ioA (rCount.atomically do pure (← get))
      let wrc ← ioA (wrCount.atomically do pure (← get))
      ioA (updateState shared fun st => { st with
        waitReadyResumeCount := wc
        readResumeCount := rc
        writeResumeCount := wrc
        readOutcome := ioOutcomeName readR
        readHex := hexField readB
        readLen := readB.size
        closeOutcome := closeOutcome })
  | _, _ =>
      ioA (storeValue shared.ack 1)
      ioA (storeValue shared.ack 2)
      ioA (storeValue shared.ack 3)
      ioA (storeValue shared.ack 4)
      ioA (storeValue shared.ack 5)
      ioA (storeValue shared.ack 6)
      ioA (updateState shared fun st => { st with
        waitReadySubmitUnparkDelta := 0
        readSubmitUnparkDelta := 0
        writeSubmitUnparkDelta := 0
        waitReadyResumeCount := 0
        readResumeCount := 0
        writeResumeCount := 0
        readOutcome := "error:other"
        readHex := "none"
        readLen := 0
        closeOutcome := "none" })
  ioA (storeFlag shared.targetDone)

private def iw3Controller (e : Runtime.Executor 256) (shared : Shared)
    (dir : String) (targetFd pipeFd : Nat) (done : Task.Join Unit) : IO Unit := do
  scheduleOn e 0 (registerIW3TargetBody shared targetFd pipeFd)
  awaitFlag shared.registered
  scheduleOn e 1 (iw3TargetBody shared dir)
  awaitFlag shared.bReady
  let (park0, unpark0, pinned0) ← waitOwnerParked e
  updateState shared fun st => { st with
    ownerParkBefore := park0
    ownerUnparkBefore := unpark0
    ownerPinnedBefore := pinned0 }
  storeValue shared.gate 1
  awaitAtLeast shared.ack 1
  let afterWait ← waitUnparkAbove e unpark0
  updateState shared fun st => { st with
    waitReadySubmitUnparkDelta := afterWait - unpark0 }
  storeValue shared.gate 2
  awaitAtLeast shared.ack 2
  let (_, unpark1, _) ← waitOwnerParked e
  storeValue shared.gate 3
  awaitAtLeast shared.ack 3
  let afterRead ← waitUnparkAbove e unpark1
  updateState shared fun st => { st with
    readSubmitUnparkDelta := afterRead - unpark1 }
  storeValue shared.gate 4
  awaitAtLeast shared.ack 4
  let (_, unpark2, _) ← waitOwnerParked e
  storeValue shared.gate 5
  awaitAtLeast shared.ack 5
  let afterWrite ← waitUnparkAbove e unpark2
  updateState shared fun st => { st with
    writeSubmitUnparkDelta := afterWrite - unpark2 }
  storeValue shared.gate 6
  awaitAtLeast shared.ack 6
  awaitFlag shared.targetDone
  let _ ← Task.Join.resolveFirst? done (Runtime.sharedPush e) ()
  pure ()

/-! ## Fixture program and main -/

private def fixtureProgram (e : Runtime.Executor 256)
    (controller : Shared → Task.Join Unit → IO Unit) : Task.Async Shared := do
  let shared ← ioA newShared
  let done ← ioA (Task.Join.new : IO (Task.Join Unit))
  let act : IO Unit := do
    try
      controller shared done
    catch err =>
      updateState shared fun st =>
        match st.controllerError with
        | some _ => st
        | none => { st with controllerError := some (ioMessage err) }
    let _ ← Task.Join.resolveFirst? done (Runtime.sharedPush e) ()
    pure ()
  let _ ← ioA (IO.asTask act _root_.Task.Priority.dedicated)
  awaitJoinAsync done
  pure shared

private def ownerTidOf (carriers : Runtime.Carriers 256) : IO (Except String Nat) := do
  let rows ← Runtime.Carriers.carrierSnapshots carriers
  match rows.find? (fun r => r.workerIndex == 0) with
  | none => pure (.error "carrierSnapshots has no row for worker 0")
  | some r =>
      match r.ownerTid with
      | some tid => pure (.ok tid)
      | none => pure (.error "worker 0 carrier row has no ownerTid")

private def runScenario (label : String)
    (program : Runtime.Executor 256 → Task.Async Shared)
    (emit : Runtime.Carriers 256 → Shared → State → Nat → IO Unit) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let result : Except IO.Error (Runtime.Carriers 256 × Shared) ←
    try
      pure (.ok (← Runtime.runCarriers e 2 (program e)))
    catch err => pure (.error err)
  match result with
  | .error err =>
      sayStderr s!"{label} error: {ioMessage err}"
      pure 2
  | .ok (carriers, shared) =>
      let st ← shared.state.atomically do pure (← get)
      match st.controllerError with
      | some msg =>
          sayStderr s!"{label} setup: {msg}"
          pure 2
      | none =>
          match ← ownerTidOf carriers with
          | .error msg =>
              sayStderr s!"{label} setup: {msg}"
              pure 2
          | .ok ownerTid =>
              emit carriers shared st ownerTid
              pure 0

private def emitIW1 (carriers : Runtime.Carriers 256) (_shared : Shared) (st : State)
    (ownerTid : Nat) : IO Unit := do
  let _ := carriers
  say (s!"record:iowakemulti|case=IW1|ownerTid={ownerTid}" ++
    s!"|controlSubmitTid={st.controlSubmitTid}" ++
    s!"|controlReadyOutcome={st.controlReadyOutcome}|controlReadyReadable={st.controlReadyReadable}" ++
    s!"|controlReadOutcome={st.controlReadOutcome}|controlReadHex={st.controlReadHex}" ++
    s!"|controlReadLen={st.controlReadLen}|controlCloseOutcome={st.controlCloseOutcome}" ++
    s!"|ownerParkBefore={st.ownerParkBefore}|ownerUnparkBefore={st.ownerUnparkBefore}" ++
    s!"|ownerPinnedBefore={st.ownerPinnedBefore}" ++
    s!"|targetSubmitTid={st.targetSubmitTid}|targetReadyOutcome={st.targetReadyOutcome}" ++
    s!"|targetReadyReadable={st.targetReadyReadable}|targetReadyWritable={st.targetReadyWritable}" ++
    s!"|targetReadOutcome={st.targetReadOutcome}|targetReadHex={st.targetReadHex}" ++
    s!"|targetReadLen={st.targetReadLen}|targetCloseOutcome={st.targetCloseOutcome}|done=1")

private def emitIW2 (carriers : Runtime.Carriers 256) (_shared : Shared) (st : State)
    (ownerTid : Nat) : IO Unit := do
  let _ := carriers
  say (s!"record:iowakemulti|case=IW2|ownerTid={ownerTid}" ++
    s!"|controlSubmitTid={st.controlSubmitTid}" ++
    s!"|controlWriteOutcome={st.controlWriteOutcome}|controlWriteAccepted={st.controlWriteAccepted}" ++
    s!"|controlWriteHex={st.controlWriteHex}|controlWriteLen={st.controlWriteLen}" ++
    s!"|controlCloseOutcome={st.controlCloseOutcome}" ++
    s!"|ownerParkBefore={st.ownerParkBefore}|ownerUnparkBefore={st.ownerUnparkBefore}" ++
    s!"|ownerPinnedBefore={st.ownerPinnedBefore}" ++
    s!"|targetSubmitTid={st.targetSubmitTid}|targetWriteOutcome={st.targetWriteOutcome}" ++
    s!"|targetWriteAccepted={st.targetWriteAccepted}|targetWriteHex={st.targetWriteHex}" ++
    s!"|targetWriteLen={st.targetWriteLen}|targetCloseOutcome={st.targetCloseOutcome}|done=1")

private def emitIW3 (carriers : Runtime.Carriers 256) (_shared : Shared) (st : State)
    (ownerTid : Nat) : IO Unit := do
  let _ := carriers
  say (s!"record:iowakemulti|case=IW3|ownerTid={ownerTid}" ++
    s!"|ownerParkBefore={st.ownerParkBefore}|ownerUnparkBefore={st.ownerUnparkBefore}" ++
    s!"|ownerPinnedBefore={st.ownerPinnedBefore}" ++
    s!"|targetSubmitTid={st.targetSubmitTid}" ++
    s!"|waitReadySubmitUnparkDelta={st.waitReadySubmitUnparkDelta}" ++
    s!"|readSubmitUnparkDelta={st.readSubmitUnparkDelta}" ++
    s!"|writeSubmitUnparkDelta={st.writeSubmitUnparkDelta}" ++
    s!"|waitReadyResumeCount={st.waitReadyResumeCount}|readResumeCount={st.readResumeCount}" ++
    s!"|writeResumeCount={st.writeResumeCount}" ++
    s!"|readOutcome={st.readOutcome}|readHex={st.readHex}|readLen={st.readLen}" ++
    s!"|closeOutcome={st.closeOutcome}|done=1")

private def runIW1 (dir : String) (controlFd targetFd : Nat) : IO UInt32 := do
  let _ := dir
  runScenario "IW1"
    (fun e => fixtureProgram e (fun shared done => iw1Controller e shared controlFd targetFd done))
    emitIW1

private def runIW2 (dir : String) (controlFd targetFd : Nat) : IO UInt32 := do
  let _ := dir
  runScenario "IW2"
    (fun e => fixtureProgram e (fun shared done => iw2Controller e shared controlFd targetFd done))
    emitIW2

private def runIW3 (dir : String) (targetFd pipeFd : Nat) : IO UInt32 := do
  runScenario "IW3"
    (fun e => fixtureProgram e (fun shared done => iw3Controller e shared dir targetFd pipeFd done))
    emitIW3

end IoWakeMultiCarrierContract

open IoWakeMultiCarrierContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["IW1", dir, controlFd, targetFd] =>
      runIW1 dir (controlFd.toNat?.getD 0) (targetFd.toNat?.getD 0)
  | ["IW2", dir, controlFd, targetFd] =>
      runIW2 dir (controlFd.toNat?.getD 0) (targetFd.toNat?.getD 0)
  | ["IW3", dir, targetFd, pipeFd] =>
      runIW3 dir (targetFd.toNat?.getD 0) (pipeFd.toNat?.getD 0)
  | _ =>
      sayStderr "usage: iowake-multicarrier-contract IW1|IW2|IW3 <dir> <fds...>"
      pure 2
