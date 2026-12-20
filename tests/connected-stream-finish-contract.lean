module

import LeanIn
import LeanIn.Net.BufWriter
import LeanIn.Net.BufReader
import LeanIn.Net.Tcp
import LeanIn.Net.Pipe
import LeanIn.Net.Process
import LeanIn.Net.Unix
import LeanIn.Net.SelfStdio
import LeanIn.Runtime.Net
import LeanIn.Runtime.Io

/-!
# Connected-stream finish contract caller

A standalone LeanIn application caller compiled and linked by
`tests/connected-stream-finish-contract.sh`. `main` dispatches the fixture's public scenario modes
`CF1`…`CF13` plus the internal child modes `CF10-child`, `CF11-pipe <result-file>` and
`CF11-file <result-file>`. Each scenario builds its own deterministic in-process fakes or local
loopback peer staging and prints one `record:streamfinish|case=CF<n>|...|done=1` line (the
self-stdio legs write their record to the named result file). The shell fixture owns the
assertions.
-/

open LeanIn
open LeanIn.Net

namespace ConnectedStreamFinishContract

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

private def eventsField (xs : Array String) : String :=
  if xs.isEmpty then "none" else String.intercalate "," xs.toList

private def ioKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def ioMessage : IO.Error → String
  | .userError m => oneLine m
  | other => oneLine (toString other)

private def netWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _ => "dns"
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io _ => "io"

private def netMessage : LeanIn.Net.Error → String
  | .connect m => oneLine m
  | .dns m => oneLine m
  | .deadline => "deadline"
  | .cancelled => "cancelled"
  | .busy => "busy"
  | .closed => "closed"
  | .io m => oneLine m

private def writerErrorName {ε : Type} : WriterError ε → String
  | .stream _ => "stream"
  | .noProgress => "noProgress"
  | .closed => "closed"
  | .busy => "busy"

private def writerResultName {ε α : Type} : Except (WriterError ε) α → String
  | .ok _ => "ok"
  | .error e => writerErrorName e

private def finishErrorName {ε : Type} : FinishError ε → String
  | .unsupported => "unsupported"
  | .stream _ => "stream"
  | .noProgress => "noProgress"
  | .closed => "closed"
  | .busy => "busy"

private def finishResultName {ε α : Type} : Except (FinishError ε) α → String
  | .ok _ => "ok"
  | .error e => finishErrorName e

private def finishNetDetail : Except (FinishError LeanIn.Net.Error) Unit → String
  | .error (.stream e) => netWord e
  | _ => "none"

private def finishNetMessage : Except (FinishError LeanIn.Net.Error) Unit → String
  | .error (.stream e) => netMessage e
  | _ => "none"

private def finishStreamDetailIo : Except (FinishError IO.Error) Unit → String
  | .error (.stream e) => ioKind e
  | _ => "none"

private def finishStreamMessageIo : Except (FinishError IO.Error) Unit → String
  | .error (.stream e) => ioMessage e
  | _ => "none"

private def finishStreamIsClosedIo : Except (FinishError IO.Error) Unit → String
  | .error (.stream e) => yesNo (LeanIn.Runtime.isConnClosed e)
  | _ => "no"

private def finishStreamIsWriteClosedIo : Except (FinishError IO.Error) Unit → String
  | .error (.stream e) => yesNo (LeanIn.Runtime.isConnWriteClosed e)
  | _ => "no"

private def finishStreamIsFinishUnsupportedIo : Except (FinishError IO.Error) Unit → String
  | .error (.stream e) => yesNo (LeanIn.Runtime.isConnFinishUnsupported e)
  | _ => "no"

private def ioErrorMessageOf {α : Type} : Except IO.Error α → String
  | .error e => ioMessage e
  | .ok _ => "none"

private def ioErrorKindOf : Except IO.Error α → String
  | .error e => ioKind e
  | .ok _ => "none"

private def isWriteClosedOf : Except IO.Error α → String
  | .error e => yesNo (LeanIn.Runtime.isConnWriteClosed e)
  | .ok _ => "no"

private def isClosedOf : Except IO.Error α → String
  | .error e => yesNo (LeanIn.Runtime.isConnClosed e)
  | .ok _ => "no"

private def isStoppedLoopOf : Except IO.Error α → String
  | .error e => yesNo (LeanIn.Runtime.Io.isStoppedLoop e)
  | .ok _ => "no"

private def isLoopGoneOf : Except IO.Error α → String
  | .error e => yesNo (LeanIn.Runtime.Io.isLoopGone e)
  | .ok _ => "no"

private def ioOutcomeName {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error e => s!"error:{ioKind e}"

private def netOutcomeName {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _ => "ok"
  | .error e => s!"error:{netWord e}"

private def netFailureWord {α : Type} : Except LeanIn.Net.Error α → String
  | .ok _ => "ok"
  | .error e => netWord e

private def netWordOutcome : Except LeanIn.Net.Error (Option ByteArray) → String
  | .ok none => "eof"
  | .ok (some _) => "data"
  | .error e => netWord e

private def eofWord {ε : Type} : Except ε (Option ByteArray) → String
  | .ok none => "eof"
  | .ok (some _) => "data"
  | .error _ => "error"

private def bytesOfOption {ε : Type} : Except ε (Option ByteArray) → ByteArray
  | .ok (some b) => b
  | _ => ByteArray.empty

private def acceptedOf {ε : Type} : Except ε Nat → Nat
  | .ok n => n
  | .error _ => 0

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def captureE {ε ε' α : Type} (a : Task.EAsync ε α) :
    Task.EAsync ε' (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def parkOn {ε : Type} (signal : Task.Join Unit) : Task.EAsync ε Unit :=
  ⟨fun k ctx => Task.Join.onReady signal ctx (fun _ ctx' => k (.ok ()) ctx')⟩

private def awaitUnit (signal : Task.Join Unit) : Task.EAsync IO.Error Unit := do
  let token ← ioAct Task.Cancel.new
  let _ ← Task.EAsync.ofAsync
    (Task.Async.await (show Task.Task Unit from ⟨signal, token⟩))
  pure ()

private def readExactly {ε α : Type} (stream : ConnectedStream ε α) (carrier : α)
    (count : Nat) : Task.EAsync ε (Option ByteArray) := do
  let mut acc := ByteArray.empty
  let mut remaining := count
  while remaining > 0 do
    let ask := min remaining 65536
    match ← stream.read carrier ask.toUInt64 with
    | none => return if acc.isEmpty then none else some acc
    | some chunk =>
        if chunk.isEmpty then
          return if acc.isEmpty then none else some acc
        else
          acc := acc ++ chunk
          remaining := if chunk.size >= remaining then 0 else remaining - chunk.size
  return some acc

/-! ## CF1 — BufferedWriter.finish, read side, close full release -/

private structure CF1State where
  pending : List ByteArray := []
  written : ByteArray := ByteArray.empty
  events : Array String := #[]
  finishCalls : Nat := 0
  closeCalls : Nat := 0
  closed : Bool := false

private structure CF1Fake where
  state : IO.Ref CF1State

private def CF1Fake.read (f : CF1Fake) (_ : UInt64) : Task.EAsync IO.Error (Option ByteArray) := do
  let s ← ioAct f.state.get
  match s.pending with
  | [] => pure none
  | chunk :: rest =>
      ioAct (f.state.set { s with pending := rest })
      pure (some chunk)

private def CF1Fake.write (f : CF1Fake) (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  ioAct (f.state.modify fun s => { s with
    written := s.written ++ bytes
    events := s.events.push "write" })
  pure bytes.size

private def CF1Fake.flush (f : CF1Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with events := s.events.push "flush" })

private def CF1Fake.close (f : CF1Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with
    closed := true
    closeCalls := s.closeCalls + 1
    events := s.events.push "close" })

private def CF1Fake.finish (f : CF1Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with
    finishCalls := s.finishCalls + 1
    events := s.events.push "finish" })

private def cf1Stream : ConnectedStream IO.Error CF1Fake where
  read := CF1Fake.read
  write := CF1Fake.write
  flush := CF1Fake.flush
  close := CF1Fake.close
  finish? := some CF1Fake.finish

private def cf1Program : Task.EAsync IO.Error Unit := do
  let payload := "finish-me".toUTF8
  let state ← ioAct (IO.mkRef ({ pending := ["read-back".toUTF8] } : CF1State))
  let fake : CF1Fake := { state := state }
  let w ← ioAct (BufferedWriter.new cf1Stream fake 64)
  let r ← liftM (BufReader.create cf1Stream fake)
  let writeRes ← captureE (BufferedWriter.write w payload)
  let _ := writerResultName writeRes
  let finish1 ← captureE (BufferedWriter.finish w)
  let preClose ← ioAct state.get
  let readRes ← captureE (BufReader.read r 9)
  let readBytes := bytesOfOption readRes
  let finish2 ← captureE (BufferedWriter.finish w)
  let writeAfter ← captureE (BufferedWriter.write w "x".toUTF8)
  let flushAfter ← captureE (BufferedWriter.flush w)
  let close1 ← captureE (BufferedWriter.close w)
  let close2 ← captureE (BufferedWriter.close w)
  let postClose ← ioAct state.get
  let finishAfterClose ← captureE (BufferedWriter.finish w)

  let emptyState ← ioAct (IO.mkRef ({} : CF1State))
  let emptyFake : CF1Fake := { state := emptyState }
  let ew ← ioAct (BufferedWriter.new cf1Stream emptyFake 64)
  let emptyFinish1 ← captureE (BufferedWriter.finish ew)
  let emptyFinish2 ← captureE (BufferedWriter.finish ew)
  let emptyAfter ← ioAct emptyState.get

  ioAct (say (s!"record:streamfinish|case=CF1|payloadHex={hexBytes payload}" ++
    s!"|payloadLen={payload.size}" ++
    s!"|preCloseEvents={eventsField preClose.events}" ++
    s!"|preCloseWrittenHex={hexField preClose.written}" ++
    s!"|preCloseWrittenLen={preClose.written.size}" ++
    s!"|preCloseFinishCalls={preClose.finishCalls}" ++
    s!"|preCloseCloseCalls={preClose.closeCalls}" ++
    s!"|readAfterHex={hexField readBytes}|readAfterLen={readBytes.size}" ++
    s!"|finish1={finishResultName finish1}|finish2={finishResultName finish2}" ++
    s!"|writeAfter={writerResultName writeAfter}|flushAfter={writerResultName flushAfter}" ++
    s!"|close1={writerResultName close1}|close2={writerResultName close2}" ++
    s!"|postCloseEvents={eventsField postClose.events}" ++
    s!"|postCloseCloseCalls={postClose.closeCalls}" ++
    s!"|postCloseFinishCalls={postClose.finishCalls}" ++
    s!"|finishAfterClose={finishResultName finishAfterClose}" ++
    s!"|emptyFinish1={finishResultName emptyFinish1}|emptyFinish2={finishResultName emptyFinish2}" ++
    s!"|emptyEvents={eventsField emptyAfter.events}" ++
    s!"|emptyFinishCalls={emptyAfter.finishCalls}" ++
    s!"|emptyCloseCalls={emptyAfter.closeCalls}|done=1"))

private def runCF1 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← Runtime.run e cf1Program
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF1 error: {err}"; pure 2

/-! ## CF2 — Unsupported capability before touching buffer/carrier; closed writer refuses -/

private structure CF2State where
  written : ByteArray := ByteArray.empty
  events : Array String := #[]
  finishCalls : Nat := 0
  closed : Bool := false

private structure CF2Fake where
  state : IO.Ref CF2State

private def CF2Fake.write (f : CF2Fake) (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  ioAct (f.state.modify fun s => { s with
    written := s.written ++ bytes
    events := s.events.push "write" })
  pure bytes.size

private def CF2Fake.flush (f : CF2Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with events := s.events.push "flush" })

private def CF2Fake.close (f : CF2Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with
    closed := true
    events := s.events.push "close" })

private def CF2Fake.finish (f : CF2Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with
    finishCalls := s.finishCalls + 1
    events := s.events.push "finish" })

private def cf2UnsupportedStream : ConnectedStream IO.Error CF2Fake where
  read := fun _ _ => pure none
  write := CF2Fake.write
  flush := CF2Fake.flush
  close := CF2Fake.close

private def cf2SupportedStream : ConnectedStream IO.Error CF2Fake where
  read := fun _ _ => pure none
  write := CF2Fake.write
  flush := CF2Fake.flush
  close := CF2Fake.close
  finish? := some CF2Fake.finish

private def cf2Stub : ConnectedStream IO.Error Unit where
  read := fun _ _ => pure none
  write := fun _ bytes => pure bytes.size
  flush := fun _ => pure ()
  close := fun _ => pure ()

private def cf2ReceiveOnly : ConnectedStream IO.Error Unit where
  read := fun _ _ => pure (some "data".toUTF8)
  write := fun _ _ => throw (IO.userError "receive-only: write refused")
  flush := fun _ => pure ()
  close := fun _ => pure ()

private def cf2Program : Task.EAsync IO.Error Unit := do
  let payload := "keep-buffered".toUTF8
  let state ← ioAct (IO.mkRef ({} : CF2State))
  let fake : CF2Fake := { state := state }
  let w ← ioAct (BufferedWriter.new cf2UnsupportedStream fake 64)
  let _ ← captureE (BufferedWriter.write w payload)
  let unsupportedFinish ← captureE (BufferedWriter.finish w)
  let eventsAfterUnsupported ← ioAct state.get
  let flushAfter ← captureE (BufferedWriter.flush w)
  let flushed ← ioAct state.get

  let streamNoneFinish ← captureE (ConnectedStream.finish cf2Stub ())
  let receiveOnlyFinish ← captureE (ConnectedStream.finish cf2ReceiveOnly ())

  let closedState ← ioAct (IO.mkRef ({} : CF2State))
  let closedFake : CF2Fake := { state := closedState }
  let cw ← ioAct (BufferedWriter.new cf2SupportedStream closedFake 64)
  let _ ← captureE (BufferedWriter.close cw)
  let closedFinish ← captureE (BufferedWriter.finish cw)
  let closedAfter ← ioAct closedState.get

  let supportedState ← ioAct (IO.mkRef ({} : CF2State))
  let supportedFake : CF2Fake := { state := supportedState }
  let sw ← ioAct (BufferedWriter.new cf2SupportedStream supportedFake 64)
  let supportedFinish ← captureE (BufferedWriter.finish sw)
  let supportedAfter ← ioAct supportedState.get

  ioAct (say (s!"record:streamfinish|case=CF2|unsupportedFinish={finishResultName unsupportedFinish}" ++
    s!"|eventsAfterUnsupported={eventsField eventsAfterUnsupported.events}" ++
    s!"|bufferedLenAfter={flushed.written.size}" ++
    s!"|flushAfterKind={writerResultName flushAfter}" ++
    s!"|flushedHex={hexField flushed.written}|flushedLen={flushed.written.size}" ++
    s!"|streamNoneFinish={finishResultName streamNoneFinish}" ++
    s!"|receiveOnlyFinish={finishResultName receiveOnlyFinish}" ++
    s!"|closedFinish={finishResultName closedFinish}" ++
    s!"|closedFinishCarrierCalls={closedAfter.finishCalls}" ++
    s!"|supportedFinish={finishResultName supportedFinish}" ++
    s!"|supportedFinishCarrierCalls={supportedAfter.finishCalls}|done=1"))

private def runCF2 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← Runtime.run e cf2Program
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF2 error: {err}"; pure 2

/-! ## CF3 — BufferedWriter finish status taxonomy -/

private inductive CF3WriteAction where
  | accept (count : Nat)
  | fail (text : String)

private structure CF3State where
  written : ByteArray := ByteArray.empty
  writeCalls : Nat := 0
  flushCalls : Nat := 0
  finishCalls : Nat := 0
  closeCalls : Nat := 0
  closed : Bool := false
  writePlan : List CF3WriteAction := []
  flushFail : Option String := none
  finishFail : Option String := none
  parkNext : Bool := false
  entered : Option (Task.Join Unit) := none
  release : Option (Task.Join Unit) := none

private structure CF3Fake where
  state : IO.Ref CF3State
  push : Task.Item → BaseIO Unit

private def CF3Fake.write (f : CF3Fake) (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  let s0 ← ioAct f.state.get
  if s0.closed then
    throw (IO.userError "write-on-closed")
  else
    let s ←
      if s0.parkNext then do
        ioAct (f.state.set { s0 with parkNext := false })
        match s0.entered, s0.release with
        | some entered, some release =>
            ioAct (Task.Join.resolveFirst entered f.push ())
            parkOn release
            ioAct f.state.get
        | _, _ => throw (IO.userError "parked-write-without-signal")
      else
        pure s0
    match s.writePlan with
    | action :: rest =>
        let s := { s with writePlan := rest }
        match action with
        | .fail text =>
            ioAct (f.state.set { s with
              writeCalls := s.writeCalls + 1 })
            throw (IO.userError text)
        | .accept count =>
            let n := min count bytes.size
            let accepted := bytes.extract 0 n
            ioAct (f.state.set { s with
              writeCalls := s.writeCalls + 1
              written := s.written ++ accepted })
            pure n
    | [] =>
        ioAct (f.state.set { s with
          writeCalls := s.writeCalls + 1
          written := s.written ++ bytes })
        pure bytes.size

private def CF3Fake.flush (f : CF3Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "flush-on-closed")
  else
    ioAct (f.state.set { s with flushCalls := s.flushCalls + 1 })
    match s.flushFail with
    | some text => throw (IO.userError text)
    | none => pure ()

private def CF3Fake.close (f : CF3Fake) : Task.EAsync IO.Error Unit := do
  ioAct (f.state.modify fun s => { s with
    closeCalls := s.closeCalls + 1
    closed := true })

private def CF3Fake.finish (f : CF3Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  ioAct (f.state.set { s with finishCalls := s.finishCalls + 1 })
  match s.finishFail with
  | some text => throw (IO.userError text)
  | none => pure ()

private def cf3Stream : ConnectedStream IO.Error CF3Fake where
  read := fun _ _ => pure none
  write := CF3Fake.write
  flush := CF3Fake.flush
  close := CF3Fake.close
  finish? := some CF3Fake.finish

private def finishStreamText : Except (FinishError IO.Error) Unit → String
  | .error (.stream e) => ioMessage e
  | .ok () => "none"
  | .error e => finishErrorName e

private def cf3Program (e : Sched.Executor LeanIn.Task.Item 256) : Task.EAsync IO.Error Unit := do
  -- (a) Busy: a parked carrier write occupies the writer.
  let entered ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let release ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let aState ← ioAct (IO.mkRef ({ parkNext := true, entered := some entered, release := some release } : CF3State))
  let aFake : CF3Fake := { state := aState, push := Runtime.sharedPush e }
  let aw ← ioAct (BufferedWriter.new cf3Stream aFake 4)
  let handle ← Task.MonadAsync.spawn (captureE (BufferedWriter.write aw "busy".toUTF8))
  awaitUnit entered
  let busyFinish ← captureE (BufferedWriter.finish aw)
  ioAct (Task.Join.resolveFirst release (Runtime.sharedPush e) ())
  let _writeDone ← Task.MonadAwait.await handle
  let busyAfterRelease ← captureE (BufferedWriter.finish aw)
  let aAfter ← ioAct aState.get

  -- (b) No progress then retry.
  let bState ← ioAct (IO.mkRef ({ writePlan := [.accept 0] } : CF3State))
  let bFake : CF3Fake := { state := bState, push := Runtime.sharedPush e }
  let bw ← ioAct (BufferedWriter.new cf3Stream bFake 64)
  let _ ← captureE (BufferedWriter.write bw "hold".toUTF8)
  let noProgressFinish ← captureE (BufferedWriter.finish bw)
  ioAct (bState.modify fun s => { s with writePlan := [] })
  let noProgressRetry ← captureE (BufferedWriter.finish bw)
  let bAfter ← ioAct bState.get

  -- (c) Carrier flush failure stored terminally, close precedence.
  let cState ← ioAct (IO.mkRef ({ flushFail := some "flush-refused" } : CF3State))
  let cFake : CF3Fake := { state := cState, push := Runtime.sharedPush e }
  let cw ← ioAct (BufferedWriter.new cf3Stream cFake 64)
  let _ ← captureE (BufferedWriter.write cw "data".toUTF8)
  let flushFailFinish ← captureE (BufferedWriter.finish cw)
  let flushFailWriteAfter ← captureE (BufferedWriter.write cw "late".toUTF8)
  let flushFailFlushAfter ← captureE (BufferedWriter.flush cw)
  let flushFailFinishAgain ← captureE (BufferedWriter.finish cw)
  let flushFailClose1 ← captureE (BufferedWriter.close cw)
  let flushFailClose2 ← captureE (BufferedWriter.close cw)
  let flushFailFinishAfterClose ← captureE (BufferedWriter.finish cw)
  let cAfter ← ioAct cState.get

  -- (d) Carrier finish failure stored terminally.
  let dState ← ioAct (IO.mkRef ({ finishFail := some "finish-refused" } : CF3State))
  let dFake : CF3Fake := { state := dState, push := Runtime.sharedPush e }
  let dw ← ioAct (BufferedWriter.new cf3Stream dFake 64)
  let _ ← captureE (BufferedWriter.write dw "fin".toUTF8)
  let finishFailResult ← captureE (BufferedWriter.finish dw)
  let finishFailClose ← captureE (BufferedWriter.close dw)
  let dAfter ← ioAct dState.get

  -- (e) Stored carrier write failure keeps finish off the carrier.
  let eState ← ioAct (IO.mkRef ({ writePlan := [.fail "write-broke"] } : CF3State))
  let eFake : CF3Fake := { state := eState, push := Runtime.sharedPush e }
  let ew ← ioAct (BufferedWriter.new cf3Stream eFake 0)
  let _ ← captureE (BufferedWriter.write ew "x".toUTF8)
  let eBefore ← ioAct eState.get
  let storedFailFinish ← captureE (BufferedWriter.finish ew)
  let eAfter ← ioAct eState.get
  let delta := (eAfter.writeCalls + eAfter.flushCalls + eAfter.finishCalls + eAfter.closeCalls) -
    (eBefore.writeCalls + eBefore.flushCalls + eBefore.finishCalls + eBefore.closeCalls)

  ioAct (say (s!"record:streamfinish|case=CF3|busyFinish={finishResultName busyFinish}" ++
    s!"|busyAfterRelease={finishResultName busyAfterRelease}" ++
    s!"|busyWrittenHex={hexField aAfter.written}|busyWrittenLen={aAfter.written.size}" ++
    s!"|noProgressFinish={finishResultName noProgressFinish}" ++
    s!"|noProgressBufferedLen={bAfter.written.size}" ++
    s!"|noProgressRetry={finishResultName noProgressRetry}" ++
    s!"|noProgressWrittenHex={hexField bAfter.written}|noProgressWrittenLen={bAfter.written.size}" ++
    s!"|noProgressFinishCalls={bAfter.finishCalls}" ++
    s!"|flushFailFinish={finishResultName flushFailFinish}" ++
    s!"|flushFailDetail={finishStreamText flushFailFinish}" ++
    s!"|flushFailWriteAfter={writerResultName flushFailWriteAfter}" ++
    s!"|flushFailFlushAfter={writerResultName flushFailFlushAfter}" ++
    s!"|flushFailFinishAgain={finishResultName flushFailFinishAgain}" ++
    s!"|flushFailClose1={writerResultName flushFailClose1}" ++
    s!"|flushFailClose2={writerResultName flushFailClose2}" ++
    s!"|flushFailFinishAfterClose={finishResultName flushFailFinishAfterClose}" ++
    s!"|flushFailCloseCalls={cAfter.closeCalls}" ++
    s!"|finishFailResult={finishResultName finishFailResult}" ++
    s!"|finishFailDetail={finishStreamText finishFailResult}" ++
    s!"|finishFailClose={writerResultName finishFailClose}" ++
    s!"|finishFailCloseCalls={dAfter.closeCalls}" ++
    s!"|storedFailFinish={finishResultName storedFailFinish}" ++
    s!"|storedFailDetail={finishStreamText storedFailFinish}" ++
    s!"|storedFailCarrierCallsDelta={delta}|done=1"))

private def runCF3 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← Runtime.run e (cf3Program e)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF3 error: {err}"; pure 2

/-! ## CF4 — QUIC-facing directional fakes -/

private inductive QuicTestError where
  | reset
  | stopSending
  | closed
  | idleTimeout
deriving Repr

private def quicWord : QuicTestError → String
  | .reset => "reset"
  | .stopSending => "stopSending"
  | .closed => "closed"
  | .idleTimeout => "idleTimeout"

private structure CF4State where
  written : ByteArray := ByteArray.empty
  engineFinCalls : Nat := 0
  pending : List ByteArray := []
  finSent : Bool := false

private structure CF4Fake where
  state : IO.Ref CF4State

private def quicAct {α : Type} (act : IO α) : Task.EAsync QuicTestError α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def CF4Fake.write (f : CF4Fake) (bytes : ByteArray) : Task.EAsync QuicTestError Nat := do
  quicAct (f.state.modify fun s => { s with written := s.written ++ bytes })
  pure bytes.size

private def CF4Fake.read (f : CF4Fake) (_ : UInt64) : Task.EAsync QuicTestError (Option ByteArray) := do
  let s ← quicAct f.state.get
  match s.pending with
  | [] => pure none
  | chunk :: rest =>
      quicAct (f.state.set { s with pending := rest })
      pure (some chunk)

private def CF4Fake.finish (f : CF4Fake) : Task.EAsync QuicTestError Unit := do
  let s ← quicAct f.state.get
  if !s.finSent then
    quicAct (f.state.set { s with finSent := true, engineFinCalls := s.engineFinCalls + 1 })
  pure ()

private def cf4SendStream : ConnectedStream QuicTestError CF4Fake where
  read := CF4Fake.read
  write := CF4Fake.write
  flush := fun _ => pure ()
  close := fun _ => pure ()
  finish? := some CF4Fake.finish

private def cf4RecvStream : ConnectedStream QuicTestError CF4Fake where
  read := CF4Fake.read
  write := CF4Fake.write
  flush := fun _ => pure ()
  close := fun _ => pure ()

private def cf4TerminationStream (err : QuicTestError) : ConnectedStream QuicTestError Unit where
  read := fun _ _ => pure none
  write := fun _ bytes => pure bytes.size
  flush := fun _ => pure ()
  close := fun _ => pure ()
  finish? := some (fun _ => throw err)

private def quicFinishDetail : Except (FinishError QuicTestError) Unit → String
  | .error (.stream e) => quicWord e
  | _ => "none"

private def cf4Program : Task.EAsync IO.Error Unit := do
  let sendState ← ioAct (IO.mkRef ({} : CF4State))
  let sendFake : CF4Fake := { state := sendState }
  let recvState ← ioAct (IO.mkRef ({ pending := ["reply".toUTF8] } : CF4State))
  let recvFake : CF4Fake := { state := recvState }
  let request := "request".toUTF8
  let writeRes ← captureE (cf4SendStream.write sendFake request)
  let _ := acceptedOf writeRes
  let sendFinish1 ← captureE (ConnectedStream.finish cf4SendStream sendFake)
  let sendFinish2 ← captureE (ConnectedStream.finish cf4SendStream sendFake)
  let sendAfter ← ioAct sendState.get
  let recvRes ← captureE (ConnectedStream.read cf4RecvStream recvFake 64)
  let recvBytes := bytesOfOption recvRes

  let resetFinish ← captureE (ConnectedStream.finish (cf4TerminationStream .reset) ())
  let stopFinish ← captureE (ConnectedStream.finish (cf4TerminationStream .stopSending) ())
  let closedFinish ← captureE (ConnectedStream.finish (cf4TerminationStream .closed) ())
  let idleFinish ← captureE (ConnectedStream.finish (cf4TerminationStream .idleTimeout) ())
  let recvOnlyFinish ← captureE (ConnectedStream.finish cf4RecvStream recvFake)

  ioAct (say (s!"record:streamfinish|case=CF4|sendFinish1={finishResultName sendFinish1}" ++
    s!"|sendFinish2={finishResultName sendFinish2}" ++
    s!"|engineFinCalls={sendAfter.engineFinCalls}" ++
    s!"|sentHex={hexField sendAfter.written}|sentLen={sendAfter.written.size}" ++
    s!"|recvAfterHex={hexField recvBytes}|recvAfterLen={recvBytes.size}" ++
    s!"|resetFinish={finishResultName resetFinish}|resetDetail={quicFinishDetail resetFinish}" ++
    s!"|stopFinish={finishResultName stopFinish}|stopDetail={quicFinishDetail stopFinish}" ++
    s!"|closedFinish={finishResultName closedFinish}|closedDetail={quicFinishDetail closedFinish}" ++
    s!"|idleFinish={finishResultName idleFinish}|idleDetail={quicFinishDetail idleFinish}" ++
    s!"|recvOnlyFinish={finishResultName recvOnlyFinish}|done=1"))

private def runCF4 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← Runtime.run e cf4Program
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF4 error: {err}"; pure 2

/-! ## CF5 — TCP ConnectedStream finish -/

private def cf5Program (port : UInt16) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client :=
    LeanIn.Net.Tcp.connectedStream
  let connectR ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port))
  match connectR with
  | .error e =>
      throw (IO.userError s!"CF5 connect failed: {netWord e}: {netMessage e}")
  | .ok client =>
      let payload := "ping-data".toUTF8
      let w ← ioAct (BufferedWriter.new stream client 64)
      let r ← liftM (BufReader.create stream client)
      let writeR ← captureE (BufferedWriter.write w payload)
      let writtenLen := acceptedOf writeR
      let finish1 ← captureE (BufferedWriter.finish w)
      let finish2 ← captureE (BufferedWriter.finish w)
      let readR ← captureE (BufReader.read r 4)
      let readBytes := bytesOfOption readR
      let readEof ← captureE (stream.read client 1)
      let writeAfterWriter ← captureE (BufferedWriter.write w "x".toUTF8)
      let flushAfterWriter ← captureE (BufferedWriter.flush w)
      let writeAfterDirect ← captureE (stream.write client "late".toUTF8)
      let closeR ← captureE (BufferedWriter.close w)
      let readAfterClose ← captureE (stream.read client 1)
      let writerFinishAfterClose ← captureE (BufferedWriter.finish w)
      let streamFinishAfterClose ← captureE (ConnectedStream.finish stream client)
      ioAct (say (s!"record:streamfinish|case=CF5|writtenHex={hexBytes payload}" ++
        s!"|writtenLen={writtenLen}" ++
        s!"|finish1={finishResultName finish1}|finish2={finishResultName finish2}" ++
        s!"|readAfterHex={hexField readBytes}|readAfterLen={readBytes.size}" ++
        s!"|readAfterEof={eofWord readEof}" ++
        s!"|writeAfterWriter={writerResultName writeAfterWriter}" ++
        s!"|flushAfterWriter={writerResultName flushAfterWriter}" ++
        s!"|writeAfterDirect={netFailureWord writeAfterDirect}" ++
        s!"|close={writerResultName closeR}" ++
        s!"|readAfterClose={netWordOutcome readAfterClose}" ++
        s!"|writerFinishAfterClose={finishResultName writerFinishAfterClose}" ++
        s!"|streamFinishAfterClose={finishResultName streamFinishAfterClose}" ++
        s!"|streamFinishAfterCloseDetail={finishNetDetail streamFinishAfterClose}|done=1"))

private def runCF5 (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← Runtime.run e (cf5Program port)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF5 error: {err}"; pure 2

/-! ## CF6 — TCP finish statuses on lifecycle boundaries -/

private def cf6Program (port : UInt16) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.Client :=
    LeanIn.Net.Tcp.connectedStream
  -- (1) fresh control
  let c1R ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port))
  match c1R with
  | .error e => throw (IO.userError s!"CF6 connect 1 failed: {netWord e}")
  | .ok c1 =>
      let freshFinish ← captureE (ConnectedStream.finish stream c1)
      let freshFinish2 ← captureE (ConnectedStream.finish stream c1)
      let freshClose ← captureE (ConnectedStream.close stream c1)
      -- (2) after close
      let c2R ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port))
      match c2R with
      | .error e => throw (IO.userError s!"CF6 connect 2 failed: {netWord e}")
      | .ok c2 =>
          let afterCloseClose ← captureE (ConnectedStream.close stream c2)
          let afterCloseFinish ← captureE (ConnectedStream.finish stream c2)
          -- (3) claimed client
          let c3R ← captureE (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port))
          match c3R with
          | .error e => throw (IO.userError s!"CF6 connect 3 failed: {netWord e}")
          | .ok c3 =>
              let claimR ← captureE (LeanIn.Net.Tcp.claim c3)
              let claimedFinish ← captureE (ConnectedStream.finish stream c3)
              let claimedClose ← captureE (LeanIn.Net.Tcp.close c3)
              ioAct (say (s!"record:streamfinish|case=CF6|claimed={netOutcomeName claimR}" ++
                s!"|freshFinish={finishResultName freshFinish}" ++
                s!"|freshFinish2={finishResultName freshFinish2}" ++
                s!"|freshClose={netOutcomeName freshClose}" ++
                s!"|afterCloseClose={netOutcomeName afterCloseClose}" ++
                s!"|afterCloseFinish={finishResultName afterCloseFinish}" ++
                s!"|afterCloseDetail={finishNetDetail afterCloseFinish}" ++
                s!"|claimedFinish={finishResultName claimedFinish}" ++
                s!"|claimedDetail={finishNetDetail claimedFinish}" ++
                s!"|claimedClose={ioOutcomeName claimedClose}|done=1"))

private def runCF6 (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← Runtime.run e (cf6Program port)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF6 error: {err}"; pure 2

/-! ## CF7 — Tcp.PinnedClient stream finish -/

private def finishStreamDetailNet : Except (FinishError LeanIn.Net.Error) Unit → String
  | .error (.stream e) => netWord e
  | _ => "none"

private def finishStreamMessageNet : Except (FinishError LeanIn.Net.Error) Unit → String
  | .error (.stream e) => netMessage e
  | _ => "none"

private def cf7Program (port : UInt16) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream LeanIn.Net.Error LeanIn.Net.Tcp.PinnedClient :=
    LeanIn.Net.Tcp.PinnedClient.connectedStream
  let connectR ← captureE (LeanIn.Net.Tcp.PinnedClient.connect (Runtime.loopback port))
  match connectR with
  | .error e => throw (IO.userError s!"CF7 connect failed: {netWord e}: {netMessage e}")
  | .ok pc =>
      -- Off-owner finish attempt through a public unbound context.
      let cell ← ioAct (Std.Mutex.new (none : Option (Except (FinishError LeanIn.Net.Error) Unit)))
      let cancel ← ioAct Task.Cancel.new
      let ctx := Task.Ctx.unbound cancel (fun _ => pure ())
      let attempt := ConnectedStream.finish stream pc
      ioAct (attempt.step (fun r _ => cell.atomically do set (some r)) ctx)
      let offR ← ioAct (cell.atomically do pure (← get))
      let (offFinish, offDetail, offMessage) := match offR with
        | some (.ok ()) => ("ok", "none", "none")
        | some (.error e) =>
            (finishErrorName e,
             (match e with | .stream ne => netWord ne | _ => "none"),
             (match e with | .stream ne => netMessage ne | _ => "none"))
        | none => ("none", "none", "none")

      let payload := "pin-data".toUTF8
      let w ← ioAct (BufferedWriter.new stream pc 64)
      let r ← liftM (BufReader.create stream pc)
      let writeR ← captureE (BufferedWriter.write w payload)
      let writtenLen := acceptedOf writeR
      let finish1 ← captureE (BufferedWriter.finish w)
      let finish2 ← captureE (BufferedWriter.finish w)
      let readR ← captureE (BufReader.read r 4)
      let readBytes := bytesOfOption readR
      let writeAfterWriter ← captureE (BufferedWriter.write w "x".toUTF8)
      let _flushAfterWriter ← captureE (BufferedWriter.flush w)
      let writeAfterDirect ← captureE (stream.write pc "late".toUTF8)
      let closeR ← captureE (BufferedWriter.close w)
      let writerFinishAfterClose ← captureE (BufferedWriter.finish w)
      let streamFinishAfterClose ← captureE (ConnectedStream.finish stream pc)
      ioAct (say (s!"record:streamfinish|case=CF7|offOwnerFinish={offFinish}" ++
        s!"|offOwnerDetail={offDetail}|offOwnerMessage={offMessage}" ++
        s!"|writeAfterOffOwner={writerResultName writeR}" ++
        s!"|writtenHex={hexBytes payload}|writtenLen={writtenLen}" ++
        s!"|finish1={finishResultName finish1}|finish2={finishResultName finish2}" ++
        s!"|readAfterHex={hexField readBytes}|readAfterLen={readBytes.size}" ++
        s!"|writeAfterWriter={writerResultName writeAfterWriter}" ++
        s!"|writeAfterDirect={netFailureWord writeAfterDirect}" ++
        s!"|close={writerResultName closeR}" ++
        s!"|writerFinishAfterClose={finishResultName writerFinishAfterClose}" ++
        s!"|streamFinishAfterClose={finishResultName streamFinishAfterClose}" ++
        s!"|streamFinishAfterCloseDetail={finishStreamDetailNet streamFinishAfterClose}|done=1"))

private def runCF7 (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        match ← Runtime.runOn lp e (cf7Program port) with
        | .ok () => pure (Except.ok () : Except IO.Error Unit)
        | .error err => pure (.error err)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF7 error: {err}"; pure 2

/-! ## CF8 — PinnedConn.stream / PinnedStream.finish on an accepted connection -/

private def ownerIO {α : Type} (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private partial def pinnedRecvUntilNewline (pc : Runtime.PinnedConn) (acc : ByteArray) :
    Runtime.Pinned (Option ByteArray) := do
  match ← Runtime.PinnedConn.recv pc 64 with
  | none => pure (if acc.isEmpty then none else some acc)
  | some chunk =>
      let next := acc ++ chunk
      if next.data.any (fun b => b == 0x0A) then
        pure (some next)
      else
        pinnedRecvUntilNewline pc next

private def pinnedFake (finish? : Option (Unit → Runtime.Pinned Unit)) :
    Runtime.PinnedStream Unit where
  read := fun _ _ => pure none
  write := fun _ bytes => pure bytes.size
  flush := fun _ => pure ()
  close := fun _ => pure ()
  finish? := finish?

private def pinnedCloseKind : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error _ => "error"

private def cf8Body : Runtime.PinnedConn → Runtime.Pinned Unit := fun pc => do
  let stream := Runtime.PinnedConn.stream
  let requestOpt ← pinnedRecvUntilNewline pc ByteArray.empty
  let request := requestOpt.getD ByteArray.empty
  let reply := "resp\n".toUTF8
  let sendReply : Runtime.Pinned (Except IO.Error Unit) :=
    Runtime.Pinned.handle
      (do Runtime.PinnedConn.send pc reply; pure (.ok ()))
      (fun e => pure (.error e))
  let sendReplyR ← sendReply
  let replyBytes := match sendReplyR with
    | .ok () => reply
    | .error _ => ByteArray.empty
  let finish1 ← Runtime.PinnedStream.finish stream pc
  let finish2 ← Runtime.PinnedStream.finish stream pc
  let sendAfterAttempt : Runtime.Pinned (Except IO.Error Unit) :=
    Runtime.Pinned.handle
      (do Runtime.PinnedConn.send pc "late".toUTF8; pure (.ok ()))
      (fun e => pure (.error e))
  let sendAfterR ← sendAfterAttempt
  let (sendAfterKind, sendAfterMsg, sendAfterWriteClosed) := match sendAfterR with
    | .ok () => ("ok", "none", "no")
    | .error e => (ioKind e, ioMessage e, yesNo (LeanIn.Runtime.isConnWriteClosed e))
  let tailOptRes : Runtime.Pinned (Except IO.Error (Option ByteArray)) :=
    Runtime.Pinned.handle
      (do let d ← Runtime.PinnedConn.recv pc 64; pure (.ok d))
      (fun e => pure (.error e))
  let tailR ← tailOptRes
  let tailBytes := match tailR with
    | .ok (some d) => d
    | _ => ByteArray.empty
  let fakeNone := pinnedFake none
  let fakeErr := pinnedFake (some (fun _ => throw (.userError "engine-reset")))
  let fakeOk := pinnedFake (some (fun _ => pure ()))
  let fakeNoneR ← Runtime.PinnedStream.finish fakeNone ()
  let fakeErrR ← Runtime.PinnedStream.finish fakeErr ()
  let fakeOkR ← Runtime.PinnedStream.finish fakeOk ()
  let closeAttempt : Runtime.Pinned (Except IO.Error Unit) :=
    Runtime.Pinned.handle
      (do Runtime.PinnedConn.close pc; pure (.ok ()))
      (fun e => pure (.error e))
  let closeR ← closeAttempt
  let finishAfterClose ← Runtime.PinnedStream.finish stream pc
  ownerIO pc (say (s!"record:streamfinish|case=CF8|requestHex={hexField request}" ++
    s!"|requestLen={request.size}" ++
    s!"|replyHex={hexField replyBytes}|replyLen={replyBytes.size}" ++
    s!"|finish1={finishResultName finish1}|finish2={finishResultName finish2}" ++
    s!"|sendAfterFinish={sendAfterKind}|sendAfterFinishMessage={sendAfterMsg}" ++
    s!"|sendAfterFinishIsWriteClosed={sendAfterWriteClosed}" ++
    s!"|tailHex={hexField tailBytes}|tailLen={tailBytes.size}" ++
    s!"|fakeNone={finishResultName fakeNoneR}" ++
    s!"|fakeErr={finishResultName fakeErrR}" ++
    s!"|fakeErrKind={finishStreamDetailIo fakeErrR}" ++
    s!"|fakeErrMessage={finishStreamMessageIo fakeErrR}" ++
    s!"|fakeOk={finishResultName fakeOkR}" ++
    s!"|close={pinnedCloseKind closeR}" ++
    s!"|finishAfterClose={finishResultName finishAfterClose}" ++
    s!"|finishAfterCloseDetail={finishStreamDetailIo finishAfterClose}" ++
    s!"|finishAfterCloseMessage={finishStreamMessageIo finishAfterClose}" ++
    s!"|finishAfterCloseIsConnClosed={finishStreamIsClosedIo finishAfterClose}|done=1"))

private def runCF8 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Std.Mutex.new false
  let cv ← Std.Condvar.new
  let addrCv := cv
  let setAddr : Std.Net.SocketAddress → IO Unit := fun addr => do
    let text := match addr with
      | .v4 a => s!"127.0.0.1:{a.port}"
      | .v6 _ => "127.0.0.1:0"
    addrCell.atomically do set (some text)
    addrEv.atomically do
      set true
      addrCv.notifyAll
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => setAddr addr
  let server ← IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e (← Runtime.Hooks.new) 2 (Runtime.loopback 0)
        (some 1) true announce cf8Body
      match outcome with
      | .ok () => say "sf|group=ok"
      | .error err => say s!"sf|group=error|error={oneLine (toString err)}"
      Runtime.Io.stop) _root_.Task.Priority.dedicated
  addrEv.atomicallyOnce cv (pred := do return (← get)) (k := pure ())
  let some addr ← addrCell.atomically do pure (← get)
    | do
        sayStderr "CF8 error: the route published no address"
        return 2
  -- Print the ready line separately from the handler record.
  say s!"sf|ready={addr}"
  let result ← IO.wait server
  match result with
  | .error err =>
      sayStderr s!"CF8 route task failed: {err}"
      pure 2
  | .ok () => pure 0

/-! ## CF9 — Pipe.connectedStream finish over an adopted socketpair -/

private structure CF9PeerData where
  readBytes : Option ByteArray := none
  eof : Bool := false
  replyWritten : Nat := 0
  closePeer : Except IO.Error Unit := .ok ()

private def cf9Program (lp : Runtime.Io.CarrierLoop) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream IO.Error Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let (left, right) ← ioAct LeanIn.Net.Pipe.pair
  let peerR ← captureE (LeanIn.Net.Pipe.End.adopt left lp)
  let clientR ← captureE (LeanIn.Net.Pipe.End.adopt right lp)
  match peerR, clientR with
  | .ok peer, .ok client =>
      let payload := "payload-123".toUTF8
      let writeR ← captureE (stream.write client payload)
      let payloadLen := acceptedOf writeR
      let rPeer ← liftM (BufReader.create stream peer)
      let rClient ← liftM (BufReader.create stream client)
      let peerJob : Task.EAsync IO.Error CF9PeerData := do
        let readR ← captureE (BufReader.read rPeer 11)
        let bytes := match readR with
          | .ok (some b) => some b
          | _ => none
        let secondR ← captureE (BufReader.read rPeer 1)
        let eof := match secondR with
          | .ok none => true
          | _ => false
        let reply := "reply-456".toUTF8
        let wr ← captureE (stream.write peer reply)
        let closePeerR ← captureE (stream.close peer)
        pure { readBytes := bytes, eof := eof, replyWritten := acceptedOf wr, closePeer := closePeerR }
      let handle ← Task.EAsync.ofAsync (Task.Async.spawn peerJob)
      let finish1 ← captureE (ConnectedStream.finish stream client)
      let finish2 ← captureE (ConnectedStream.finish stream client)
      let readR ← captureE (BufReader.read rClient 9)
      let readBytes := bytesOfOption readR
      let writeAfter ← captureE (stream.write client "late".toUTF8)
      let pr ← Task.MonadAwait.await handle
      let closeClientR ← captureE (stream.close client)
      let finishAfterClose ← captureE (ConnectedStream.finish stream client)
      let directShutdown ← captureE (Runtime.Io.shutdown client)
      let peerBytes := pr.readBytes.getD ByteArray.empty
      ioAct (say (s!"record:streamfinish|case=CF9|payloadHex={hexBytes payload}" ++
        s!"|payloadLen={payloadLen}" ++
        s!"|peerReadHex={hexField peerBytes}|peerReadLen={peerBytes.size}" ++
        s!"|peerEof={yesNo pr.eof}" ++
        s!"|finish1={finishResultName finish1}|finish2={finishResultName finish2}" ++
        s!"|readAfterHex={hexField readBytes}|readAfterLen={readBytes.size}" ++
        s!"|writeAfterKind={ioErrorKindOf writeAfter}" ++
        s!"|writeAfterIsWriteClosed={isWriteClosedOf writeAfter}" ++
        s!"|closeClient={ioOutcomeName closeClientR}" ++
        s!"|finishAfterClose={finishResultName finishAfterClose}" ++
        s!"|finishAfterCloseDetail={finishStreamDetailIo finishAfterClose}" ++
        s!"|finishAfterCloseMessage={finishStreamMessageIo finishAfterClose}" ++
        s!"|finishAfterCloseIsClosed={finishStreamIsClosedIo finishAfterClose}" ++
        s!"|directShutdownAfterClose={ioErrorKindOf directShutdown}" ++
        s!"|directShutdownIsClosed={isClosedOf directShutdown}" ++
        s!"|closePeer={ioOutcomeName pr.closePeer}|done=1"))
  | .error e, _ => throw (IO.userError s!"CF9 adopt peer failed: {e}")
  | _, .error e => throw (IO.userError s!"CF9 adopt client failed: {e}")

private def runCF9 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        match ← Runtime.runOn lp e (cf9Program lp) with
        | .ok () => pure (Except.ok () : Except IO.Error Unit)
        | .error err => pure (.error err)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF9 error: {err}"; pure 2

/-! ## CF10 — Process managed stdio inherits finish -/

private partial def readAllStream (stream : ConnectedStream IO.Error Runtime.Conn)
    (c : Runtime.Conn) (acc : ByteArray) (fuel : Nat) :
    Task.EAsync IO.Error (ByteArray × Bool) := do
  if fuel == 0 then
    pure (acc, false)
  else
    let r ← captureE (stream.read c 65536)
    match r with
    | .ok none => pure (acc, true)
    | .ok (some chunk) =>
        if chunk.isEmpty then pure (acc, true)
        else readAllStream stream c (acc ++ chunk) (fuel - 1)
    | .error _ => pure (acc, false)

private partial def cf10ReadLoop (stdin : IO.FS.Stream) : IO Unit := do
  let line ← stdin.getLine
  if line.isEmpty then pure () else cf10ReadLoop stdin

private def cf10Child : IO UInt32 := do
  let stdin ← IO.getStdin
  cf10ReadLoop stdin
  IO.print "child-response\n"
  (← IO.getStdout).flush
  pure 0

private def waitField : LeanIn.Runtime.ProcessTermination → String
  | .exited 0 => "exited:0"
  | _ => "other"

private def cf10Fallback (spawn : String) (stdinPresent stdoutPresent : String) :
    Task.EAsync IO.Error Unit :=
  ioAct (say (s!"record:streamfinish|case=CF10|spawn={spawn}" ++
    s!"|stdinPresent={stdinPresent}|stdoutPresent={stdoutPresent}" ++
    "|requestHex=none|requestLen=0|finish1=none|finish1Kind=none|finish1Message=none" ++
    "|finish1IsFinishUnsupported=no|finish2=none|finish2Kind=none|finish2Message=none" ++
    "|finish2IsFinishUnsupported=no|writeAfterFinish=none|writeAfterIsWriteClosed=no" ++
    "|closeIn=none|responseHex=none|responseLen=0|stdoutEof=no|closeOut=none" ++
    "|wait=other|done=1"))

private def cf10Program (self : String) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream IO.Error Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let spawnR ← captureE (LeanIn.Net.Process.spawn self #["CF10-child"])
  match spawnR with
  | .error _ => cf10Fallback "error" "no" "no"
  | .ok proc =>
      let stdinOpt := LeanIn.Net.Process.stdin proc
      let stdoutOpt := LeanIn.Net.Process.stdout proc
      let request := "parent-request\n".toUTF8
      match stdinOpt, stdoutOpt with
      | some connIn, some connOut =>
          let writeR ← captureE (stream.write connIn request)
          let requestLen := acceptedOf writeR
          let finish1 ← captureE (ConnectedStream.finish stream connIn)
          let finish2 ← captureE (ConnectedStream.finish stream connIn)
          let writeAfter ← captureE (stream.write connIn "late\n".toUTF8)
          let closeInR ← captureE (stream.close connIn)
          let (response, stdoutEof) ← readAllStream stream connOut ByteArray.empty 1024
          let closeOutR ← captureE (stream.close connOut)
          let waitR ← captureE (LeanIn.Net.Process.wait proc)
          let waitText := match waitR with
            | .ok t => waitField t
            | .error _ => "other"
          ioAct (say (s!"record:streamfinish|case=CF10|spawn=ok|stdinPresent=yes" ++
            s!"|stdoutPresent=yes|requestHex={hexBytes request}|requestLen={requestLen}" ++
            s!"|finish1={finishResultName finish1}" ++
            s!"|finish1Kind={finishStreamDetailIo finish1}" ++
            s!"|finish1Message={finishStreamMessageIo finish1}" ++
            s!"|finish1IsFinishUnsupported={finishStreamIsFinishUnsupportedIo finish1}" ++
            s!"|finish2={finishResultName finish2}" ++
            s!"|finish2Kind={finishStreamDetailIo finish2}" ++
            s!"|finish2Message={finishStreamMessageIo finish2}" ++
            s!"|finish2IsFinishUnsupported={finishStreamIsFinishUnsupportedIo finish2}" ++
            s!"|writeAfterFinish={ioOutcomeName writeAfter}" ++
            s!"|writeAfterIsWriteClosed={isWriteClosedOf writeAfter}" ++
            s!"|closeIn={ioOutcomeName closeInR}" ++
            s!"|responseHex={hexField response}|responseLen={response.size}" ++
            s!"|stdoutEof={yesNo stdoutEof}" ++
            s!"|closeOut={ioOutcomeName closeOutR}" ++
            s!"|wait={waitText}|done=1"))
      | _, _ =>
          cf10Fallback "ok" (yesNo stdinOpt.isSome) (yesNo stdoutOpt.isSome)

private def runCF10 (self : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        match ← Runtime.runOn lp e (cf10Program self) with
        | .ok () => pure (Except.ok () : Except IO.Error Unit)
        | .error err => pure (.error err)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF10 error: {err}"; pure 2

/-! ## CF11 — Self-stdio inherits Pipe finish -/

private def cf11PipeProgram (resultPath : String) : Task.EAsync IO.Error Unit := do
  let out ← Runtime.selfStdout
  let inp ← Runtime.selfStdin
  let stream : ConnectedStream IO.Error Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let ready := "child-ready\n".toUTF8
  let _ ← stream.write out ready
  let finish1 ← captureE (ConnectedStream.finish stream out)
  let finish2 ← captureE (ConnectedStream.finish stream out)
  let writeAfter ← captureE (stream.write out "late".toUTF8)
  let closeOutR ← captureE (stream.close out)
  let rIn ← liftM (BufReader.create stream inp)
  let readR ← captureE (BufReader.read rIn 10)
  let readBytes := bytesOfOption readR
  let line := s!"record:streamfinish|case=CF11|leg=pipe|finish1={finishResultName finish1}" ++
    s!"|finish1Kind={finishStreamDetailIo finish1}" ++
    s!"|finish1Message={finishStreamMessageIo finish1}" ++
    s!"|finish1IsFinishUnsupported={finishStreamIsFinishUnsupportedIo finish1}" ++
    s!"|finish2={finishResultName finish2}" ++
    s!"|finish2Kind={finishStreamDetailIo finish2}" ++
    s!"|finish2Message={finishStreamMessageIo finish2}" ++
    s!"|finish2IsFinishUnsupported={finishStreamIsFinishUnsupportedIo finish2}" ++
    s!"|writeAfter={ioOutcomeName writeAfter}" ++
    s!"|writeAfterIsWriteClosed={isWriteClosedOf writeAfter}" ++
    s!"|closeOut={ioOutcomeName closeOutR}" ++
    s!"|readAfterFinishHex={hexField readBytes}|readAfterFinishLen={readBytes.size}|done=1"
  ioAct (IO.FS.writeFile ⟨resultPath⟩ (line ++ "\n"))

private def runCF11Pipe (resultPath : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (cf11PipeProgram resultPath)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF11-pipe error: {err}"; pure 2

private def cf11FileProgram (resultPath : String) : Task.EAsync IO.Error Unit := do
  let adoptR ← captureE Runtime.selfStdout
  let line ← match adoptR with
    | .error e =>
        pure (s!"record:streamfinish|case=CF11|leg=file|adoptOutcome=error" ++
          s!"|adoptKind={ioKind e}|adoptMessage={ioMessage e}" ++
          "|finish=none|finishKind=none|finishMessage=none|finishIsFinishUnsupported=no" ++
          "|closeOut=none|done=1")
    | .ok out => do
        let stream : ConnectedStream IO.Error Runtime.Conn := LeanIn.Net.Pipe.connectedStream
        let finishR ← captureE (ConnectedStream.finish stream out)
        let closeOutR ← captureE (stream.close out)
        let line := s!"record:streamfinish|case=CF11|leg=file|adoptOutcome=ok" ++
          s!"|adoptKind=none|adoptMessage=none|finish={finishResultName finishR}" ++
          s!"|finishKind={finishStreamDetailIo finishR}" ++
          s!"|finishMessage={finishStreamMessageIo finishR}" ++
          s!"|finishIsFinishUnsupported={finishStreamIsFinishUnsupportedIo finishR}" ++
          s!"|closeOut={ioOutcomeName closeOutR}|done=1"
        pure line
  ioAct (IO.FS.writeFile ⟨resultPath⟩ (line ++ "\n"))

private def runCF11File (resultPath : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (cf11FileProgram resultPath)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF11-file error: {err}"; pure 2

/-! ## CF12 — Unix-domain carrier finish through Pipe.connectedStream -/

private def cf12Program (path : String) : Task.EAsync IO.Error Unit := do
  let stream : ConnectedStream IO.Error Runtime.Conn := LeanIn.Net.Pipe.connectedStream
  let connector := LeanIn.Net.Unix.connector
  let connR ← captureE (connector.connect path.toUTF8)
  match connR with
  | .error e =>
      ioAct (say (s!"record:streamfinish|case=CF12|connected=error:{ioKind e}" ++
        "|writtenHex=none|writtenLen=0|finish1=none|finish2=none" ++
        "|readAfterHex=none|readAfterLen=0|writeAfterKind=none" ++
        "|writeAfterIsWriteClosed=no|close=none|finishAfterClose=none" ++
        "|finishAfterCloseDetail=none|finishAfterCloseMessage=none" ++
        "|finishAfterCloseIsClosed=no|directShutdownAfterClose=none" ++
        "|directShutdownIsClosed=no|done=1"))
  | .ok conn =>
      let request := "uds-req".toUTF8
      let writeR ← captureE (stream.write conn request)
      let writtenLen := acceptedOf writeR
      let finish1 ← captureE (ConnectedStream.finish stream conn)
      let finish2 ← captureE (ConnectedStream.finish stream conn)
      let readR ← captureE (stream.read conn 64)
      let readBytes := bytesOfOption readR
      let readEof ← captureE (stream.read conn 1)
      let writeAfter ← captureE (stream.write conn "late".toUTF8)
      let closeR ← captureE (stream.close conn)
      let finishAfterClose ← captureE (ConnectedStream.finish stream conn)
      let directShutdown ← captureE (Runtime.Io.shutdown conn)
      ioAct (say (s!"record:streamfinish|case=CF12|connected=ok" ++
        s!"|writtenHex={hexBytes request}|writtenLen={writtenLen}" ++
        s!"|finish1={finishResultName finish1}|finish2={finishResultName finish2}" ++
        s!"|readAfterHex={hexField readBytes}|readAfterLen={readBytes.size}" ++
        s!"|readAfterEof={eofWord readEof}" ++
        s!"|writeAfterKind={ioErrorKindOf writeAfter}" ++
        s!"|writeAfterIsWriteClosed={isWriteClosedOf writeAfter}" ++
        s!"|close={ioOutcomeName closeR}" ++
        s!"|finishAfterClose={finishResultName finishAfterClose}" ++
        s!"|finishAfterCloseDetail={finishStreamDetailIo finishAfterClose}" ++
        s!"|finishAfterCloseMessage={finishStreamMessageIo finishAfterClose}" ++
        s!"|finishAfterCloseIsClosed={finishStreamIsClosedIo finishAfterClose}" ++
        s!"|directShutdownAfterClose={ioErrorKindOf directShutdown}" ++
        s!"|directShutdownIsClosed={isClosedOf directShutdown}|done=1"))

private def runCF12 (path : String) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try
      Runtime.withCarrierLoop fun lp => do
        match ← Runtime.runOn lp e (cf12Program path) with
        | .ok () => pure (Except.ok () : Except IO.Error Unit)
        | .error err => pure (.error err)
    catch err => pure (.error err)
  match outcome with
  | .ok () => pure 0
  | .error err => sayStderr s!"CF12 error: {err}"; pure 2

/-! ## CF13 — Tcp released-loop failed finish retains stored shutdown failure -/
private def cf13AfterRelease (client : LeanIn.Net.Tcp.Client) : Task.EAsync IO.Error Unit := do
  let finish1 ← captureE (ConnectedStream.finish LeanIn.Net.Tcp.connectedStream client)
  let finish2 ← captureE (ConnectedStream.finish LeanIn.Net.Tcp.connectedStream client)
  let shutdown1 ← captureE (LeanIn.Net.Tcp.shutdown client)
  let shutdown2 ← captureE (LeanIn.Net.Tcp.shutdown client)
  ioAct (say (s!"record:streamfinish|case=CF13|finish1={finishResultName finish1}" ++
    s!"|finish1Detail={finishNetDetail finish1}" ++
    s!"|finish1Message={finishNetMessage finish1}" ++
    s!"|finish2={finishResultName finish2}" ++
    s!"|finish2Detail={finishNetDetail finish2}" ++
    s!"|finish2Message={finishNetMessage finish2}" ++
    s!"|shutdown1={ioOutcomeName shutdown1}" ++
    s!"|shutdown1Message={ioErrorMessageOf shutdown1}" ++
    s!"|shutdown1IsStoppedLoop={isStoppedLoopOf shutdown1}" ++
    s!"|shutdown1IsLoopGone={isLoopGoneOf shutdown1}" ++
    s!"|shutdown2={ioOutcomeName shutdown2}" ++
    s!"|shutdown2Message={ioErrorMessageOf shutdown2}" ++
    s!"|shutdown2IsStoppedLoop={isStoppedLoopOf shutdown2}" ++
    s!"|shutdown2IsLoopGone={isLoopGoneOf shutdown2}|done=1"))

private def runCF13 (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let connected : Except LeanIn.Net.Error LeanIn.Net.Tcp.Client ←
    try
      Runtime.withCarrierLoop fun lp => do
        match ← Runtime.runOn lp e (LeanIn.Net.Tcp.connectAddr (Runtime.loopback port)) with
        | .ok client => pure (.ok client)
        | .error err => pure (.error err)
    catch err => pure (.error (.io (toString err)))
  match connected with
  | .error err =>
      sayStderr s!"CF13 connect error: {netWord err}"
      pure 2
  | .ok client =>
      match ← Runtime.run e (cf13AfterRelease client) with
      | .ok () => pure 0
      | .error err => sayStderr s!"CF13 error: {err}"; pure 2

end ConnectedStreamFinishContract

open ConnectedStreamFinishContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["CF1"] => runCF1
  | ["CF2"] => runCF2
  | ["CF3"] => runCF3
  | ["CF4"] => runCF4
  | ["CF5", port] => runCF5 ((port.toNat?.getD 0).toUInt16)
  | ["CF6", port] => runCF6 ((port.toNat?.getD 0).toUInt16)
  | ["CF7", port] => runCF7 ((port.toNat?.getD 0).toUInt16)
  | ["CF8"] => runCF8
  | ["CF9"] => runCF9
  | ["CF10", self] => runCF10 self
  | ["CF10-child"] => cf10Child
  | ["CF11-pipe", resultPath] => runCF11Pipe resultPath
  | ["CF11-file", resultPath] => runCF11File resultPath
  | ["CF12", path] => runCF12 path
  | ["CF13", port] => runCF13 ((port.toNat?.getD 0).toUInt16)
  | _ =>
      sayStderr "usage: connected-stream-finish-contract CF1..CF13 | CF10 <self> | CF10-child | CF11-pipe <file> | CF11-file <file> | CF12 <path> | CF13 <port>"
      pure 2
