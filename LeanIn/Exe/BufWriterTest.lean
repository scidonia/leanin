module

import LeanIn
import LeanIn.Net.BufWriter

/-!
# The test-only consumer for the buffered writer

`lake exe bufWriterTest <mode>` drives `LeanIn.Net.BufferedWriter` against a deterministic in-process
`ConnectedStream` fake. It is a test driver, not library surface: every mode prints one structured
`bufWriterTest|<mode>|field=value` record on stdout, and `tests/buf-writer.sh` owns the assertions.

The fake records the bytes it actually accepted, how many carrier write calls carried them, its flush and close
calls, and an ordered event log, so a check observes what reached the carrier rather than what the writer was
asked to write. A scripted write plan can accept a chosen prefix, accept zero bytes, or fail with a fixed typed
error. The `overlap` mode parks the first carrier write on a `Join`, so an overlapping operation is
deterministic rather than timing-dependent. No mode reaches a network service or reads a live clock.
-/

open LeanIn
open LeanIn.Net

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def resultName (e : WriterError IO.Error) : String :=
  match e with
  | .stream err => "stream:" ++ toString err
  | .noProgress => "noProgress"
  | .closed => "closed"
  | .busy => "busy"

private def unitResult : Except (WriterError IO.Error) Unit → String
  | .ok () => "ok"
  | .error e => resultName e

private def natResult : Except (WriterError IO.Error) Nat → String
  | .ok n => "ok:" ++ toString n
  | .error e => resultName e

/-- Run a writer operation and keep its result as a value on this driver's channel, so an expected failure is
recorded rather than ending the run. -/
private def writerRun {α : Type} (a : Task.EAsync (WriterError IO.Error) α) :
    Task.EAsync IO.Error (Except (WriterError IO.Error) α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def expectNat (r : Except (WriterError IO.Error) Nat) : Task.EAsync IO.Error Nat :=
  match r with
  | .ok n => pure n
  | .error e => throw (IO.userError s!"unexpected writer failure: {resultName e}")

/-- Park the current computation until `signal` is resolved. -/
private def parkOn (signal : Task.Join Unit) : Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => Task.Join.onReady signal ctx (fun _ ctx' => k (.ok ()) ctx')⟩

/-- Await a plain `Unit` cell: a resolved cell continues in this step, and a pending one registers a waiter. -/
private def awaitUnit (signal : Task.Join Unit) : Task.EAsync IO.Error Unit := do
  let token ← ioAct Task.Cancel.new
  let _ ← Task.EAsync.ofAsync
    (Task.Async.await (show Task.Task Unit from ⟨signal, token⟩))
  pure ()

/-- The sentinel a cancelled parked writer task is settled with, so the awaiter can prove the cancellation
reached its terminal value rather than leaving the task parked. -/
private def cancelSentinel : WriterError IO.Error :=
  .stream (IO.userError "cancel-sentinel")

/-- Cancel a spawned writer operation, then await the handle and return the sentinel it settled with. The
caller resolves the operation's release `Join` afterwards so the parked continuation reaches its token check. -/
private def cancelAndAwait {α : Type} (e : LeanIn.Runtime.Executor 256)
    (h : Task.Task (Except IO.Error α)) (sentinel : α) : Task.EAsync IO.Error α := do
  ioAct (Task.Task.cancel h (LeanIn.Runtime.sharedPush e) (.ok sentinel))
  Task.MonadAwait.await h

/-- A zero-delay harness-clock turn: one driver instant, no live clock. -/
private def yield0 (clock : LeanIn.Runtime.Clock) : Task.EAsync IO.Error Unit :=
  Task.EAsync.ofAsync (clock.sleep 0)

private def bytesField (bytes : ByteArray) : String :=
  if bytes.isEmpty then "none" else String.fromUTF8! bytes

/-! ## A deterministic fake carrier -/

/-- One scripted carrier-write step: accept at most a given count, fail with a fixed error, or record an accepted
prefix in the same call and then fail without returning a count. -/
private inductive WriteAction where
  | accept (count : Nat)
  | fail (text : String)
  | failAfter (count : Nat) (text : String)

private structure FakeState where
  /-- The bytes the carrier accepted, in the order it accepted them. -/
  written : ByteArray := ByteArray.empty
  /-- The bytes offered to the most recent carrier write that failed; separate from the accepted sink. -/
  failedOffered : ByteArray := ByteArray.empty
  /-- How many write calls accepted at least one byte. -/
  writes : Nat := 0
  /-- Every write call that reached the carrier, including zero-byte and failing ones. -/
  writeCalls : Nat := 0
  /-- How many carrier flush calls completed. -/
  flushes : Nat := 0
  /-- Every carrier flush call that reached the carrier. -/
  flushCalls : Nat := 0
  /-- Every carrier close call that reached the carrier. -/
  closeCalls : Nat := 0
  /-- The ordered carrier events: `write:<bytes>`, `write:0`, `write-failed:<text>`,
  `write-failed-after:<prefix>:<text>`, `flush`, `flush-failed`, `close`, and `close-failed`. -/
  events : Array String := #[]
  /-- The carrier has closed and refuses later operations. -/
  closed : Bool := false
  /-- The remaining scripted write steps; an empty plan accepts the whole offered buffer. -/
  writePlan : List WriteAction := []
  /-- The carrier flush fails with this text instead of succeeding. -/
  flushFail : Option String := none
  /-- The carrier close fails with this text instead of releasing the stream. -/
  closeFail : Option String := none
  /-- The first write parks after announcing itself, so an overlap can be issued deterministically. -/
  parkNext : Bool := false
  /-- The cell the parked write resolves once it is inside the carrier write. -/
  entered : Option (Task.Join Unit) := none
  /-- The cell the parked write waits on before it accepts its bytes. -/
  release : Option (Task.Join Unit) := none
  /-- The next flush parks after announcing itself, before recording the flush call. -/
  parkFlushNext : Bool := false
  /-- The cell the parked flush resolves once it is inside the carrier flush. -/
  flushEntered : Option (Task.Join Unit) := none
  /-- The cell the parked flush waits on before it records its call. -/
  flushRelease : Option (Task.Join Unit) := none
  /-- The next close parks after announcing itself, before recording the close call. -/
  parkCloseNext : Bool := false
  /-- The cell the parked close resolves once it is inside the carrier close. -/
  closeEntered : Option (Task.Join Unit) := none
  /-- The cell the parked close waits on before it records its call. -/
  closeRelease : Option (Task.Join Unit) := none

private structure Fake where
  state : IO.Ref FakeState
  /-- The shared route a parked write uses to release its awaiter. -/
  push : Task.Item → BaseIO Unit

private def Fake.write (f : Fake) (bytes : ByteArray) : Task.EAsync IO.Error Nat := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "write-on-closed")
  else
    let s ←
      if s.parkNext then do
        ioAct (f.state.set { s with parkNext := false })
        match s.entered, s.release with
        | some entered, some release =>
            ioAct (Task.Join.resolveFirst entered f.push ())
            parkOn release
            ioAct f.state.get
        | _, _ => throw (IO.userError "parked-write-without-signal")
      else
        pure s
    match s.writePlan with
    | action :: rest =>
        let s := { s with writePlan := rest }
        match action with
        | .fail text =>
            ioAct (f.state.set { s with
              writeCalls := s.writeCalls + 1
              failedOffered := bytes
              events := s.events.push s!"write-failed:{text}" })
            throw (IO.userError text)
        | .failAfter count text =>
            let n := min count bytes.size
            let accepted := bytes.extract 0 n
            ioAct (f.state.set { s with
              writeCalls := s.writeCalls + 1
              writes := if n == 0 then s.writes else s.writes + 1
              written := s.written ++ accepted
              failedOffered := bytes
              events := s.events.push s!"write-failed-after:{String.fromUTF8! accepted}:{text}" })
            throw (IO.userError text)
        | .accept count =>
            let n := min count bytes.size
            let accepted := bytes.extract 0 n
            ioAct (f.state.set { s with
              writeCalls := s.writeCalls + 1
              writes := if n == 0 then s.writes else s.writes + 1
              written := s.written ++ accepted
              events := s.events.push (if n == 0 then "write:0" else s!"write:{String.fromUTF8! accepted}") })
            return n
    | [] =>
        ioAct (f.state.set { s with
          writeCalls := s.writeCalls + 1
          writes := if bytes.isEmpty then s.writes else s.writes + 1
          written := s.written ++ bytes
          events := if bytes.isEmpty then s.events else s.events.push s!"write:{String.fromUTF8! bytes}" })
        return bytes.size

private def Fake.flush (f : Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  if s.closed then
    throw (IO.userError "flush-on-closed")
  else
    let s ←
      if s.parkFlushNext then do
        ioAct (f.state.set { s with parkFlushNext := false })
        match s.flushEntered, s.flushRelease with
        | some entered, some release =>
            ioAct (Task.Join.resolveFirst entered f.push ())
            parkOn release
            ioAct f.state.get
        | _, _ => throw (IO.userError "parked-flush-without-signal")
      else
        pure s
    let s := { s with flushCalls := s.flushCalls + 1 }
    match s.flushFail with
    | some text =>
        ioAct (f.state.set { s with events := s.events.push "flush-failed" })
        throw (IO.userError text)
    | none =>
        ioAct (f.state.set { s with
          flushes := s.flushes + 1
          events := s.events.push "flush" })

private def Fake.close (f : Fake) : Task.EAsync IO.Error Unit := do
  let s ← ioAct f.state.get
  let s ←
    if s.parkCloseNext then do
      ioAct (f.state.set { s with parkCloseNext := false })
      match s.closeEntered, s.closeRelease with
      | some entered, some release =>
          ioAct (Task.Join.resolveFirst entered f.push ())
          parkOn release
          ioAct f.state.get
      | _, _ => throw (IO.userError "parked-close-without-signal")
    else
      pure s
  let s := { s with closeCalls := s.closeCalls + 1 }
  match s.closeFail with
  | some text =>
      ioAct (f.state.set { s with events := s.events.push "close-failed" })
      throw (IO.userError text)
  | none =>
      ioAct (f.state.set { s with
        closed := true
        events := s.events.push "close" })

private def fakeStream : ConnectedStream IO.Error Fake where
  read := fun _ _ => pure none
  write := Fake.write
  flush := Fake.flush
  close := Fake.close

private def newFake (e : LeanIn.Runtime.Executor 256) (initial : FakeState) :
    Task.EAsync IO.Error Fake := do
  let state ← ioAct (IO.mkRef initial)
  return { state := state, push := LeanIn.Runtime.sharedPush e }

private def openWriter (fake : Fake) (threshold : Nat) : Task.EAsync IO.Error (BufferedWriter IO.Error Fake) :=
  ioAct (BufferedWriter.new fakeStream fake threshold)

private def eventsField (s : FakeState) : String :=
  if s.events.isEmpty then "none" else String.intercalate "," s.events.toList

/-! ## Checks -/

private def thresholdProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 5
  let first ← writerRun (BufferedWriter.write w "ab".toUTF8)
  let afterFirst ← ioAct fake.state.get
  let second ← writerRun (BufferedWriter.write w "cde".toUTF8)
  let afterSecond ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|threshold|first={natResult first}|firstWritten={bytesField afterFirst.written}|firstWrites={afterFirst.writes}|second={natResult second}|submitted={bytesField afterSecond.written}|submits={afterSecond.writes}")

private def zeroThresholdProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 0
  let first ← writerRun (BufferedWriter.write w "ab".toUTF8)
  let afterFirst ← ioAct fake.state.get
  let second ← writerRun (BufferedWriter.write w "cd".toUTF8)
  let afterSecond ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|zero-threshold|first={natResult first}|afterFirst={bytesField afterFirst.written}|firstSubmits={afterFirst.writes}|second={natResult second}|afterSecond={bytesField afterSecond.written}|secondSubmits={afterSecond.writes}")

private def flushProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 8
  let accepted ← writerRun (BufferedWriter.write w "flush".toUTF8)
  let buffered ← ioAct fake.state.get
  let flushed ← writerRun (BufferedWriter.flush w)
  let after ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|flush|write={natResult accepted}|buffered={bytesField buffered.written}|flush={unitResult flushed}|submitted={bytesField after.written}|flushes={after.flushes}|events={eventsField after}")

/-- A carrier flush error is stored terminally: later writes and flushes return it without carrier I/O, close
skips drain and carrier flush and makes one carrier-close attempt, and the writer is closed afterwards. -/
private def flushErrorProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e { flushFail := some "flush-refused" }
  let w ← openWriter fake 8
  let accepted ← writerRun (BufferedWriter.write w "data".toUTF8)
  let buffered ← ioAct fake.state.get
  let flushed ← writerRun (BufferedWriter.flush w)
  let afterFlush ← ioAct fake.state.get
  let secondWrite ← writerRun (BufferedWriter.write w "late".toUTF8)
  let afterSecondWrite ← ioAct fake.state.get
  let secondFlush ← writerRun (BufferedWriter.flush w)
  let afterSecondFlush ← ioAct fake.state.get
  let closed ← writerRun (BufferedWriter.close w)
  let afterClose ← ioAct fake.state.get
  let postWrite ← writerRun (BufferedWriter.write w "x".toUTF8)
  let postFlush ← writerRun (BufferedWriter.flush w)
  let reClose ← writerRun (BufferedWriter.close w)
  let afterReClose ← ioAct fake.state.get

  let drainFake ← newFake e { writePlan := [.fail "write-refused"] }
  let drainWriter ← openWriter drainFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write drainWriter "data".toUTF8))
  let drainBuffered ← ioAct drainFake.state.get
  let drainFlush ← writerRun (BufferedWriter.flush drainWriter)
  let drainAfterFlush ← ioAct drainFake.state.get
  let drainSecondWrite ← writerRun (BufferedWriter.write drainWriter "late".toUTF8)
  let drainAfterSecondWrite ← ioAct drainFake.state.get
  let drainSecondFlush ← writerRun (BufferedWriter.flush drainWriter)
  let drainAfterSecondFlush ← ioAct drainFake.state.get
  let drainClose ← writerRun (BufferedWriter.close drainWriter)
  let drainAfterClose ← ioAct drainFake.state.get
  let drainPostWrite ← writerRun (BufferedWriter.write drainWriter "x".toUTF8)
  let drainPostFlush ← writerRun (BufferedWriter.flush drainWriter)
  let drainReClose ← writerRun (BufferedWriter.close drainWriter)
  let drainAfterReClose ← ioAct drainFake.state.get
  ioAct (IO.println s!"bufWriterTest|flush-error|write={natResult accepted}|buffered={bytesField buffered.written}|flush={unitResult flushed}|submitted={bytesField afterFlush.written}|flushes={afterFlush.flushes}|events={eventsField afterFlush}|secondWrite={natResult secondWrite}|secondWritten={bytesField afterSecondWrite.written}|secondWriteCalls={afterSecondWrite.writeCalls}|secondFlush={unitResult secondFlush}|secondFlushCalls={afterSecondFlush.flushCalls}|closeAfterStored={unitResult closed}|closeAfterStoredAttempts={afterClose.closeCalls}|closeAfterStoredWriteCalls={afterClose.writeCalls}|closeAfterStoredFlushCalls={afterClose.flushCalls}|closeAfterStoredEvents={eventsField afterClose}|postCloseWrite={natResult postWrite}|postCloseFlush={unitResult postFlush}|reClose={unitResult reClose}|reCloseAttempts={afterReClose.closeCalls}|drainFail={unitResult drainFlush}|drainFailBuffered={bytesField drainBuffered.written}|drainFailOffered={bytesField drainAfterFlush.failedOffered}|drainFailWriteCalls={drainAfterReClose.writeCalls}|drainFailFlushCalls={drainAfterReClose.flushCalls}|drainFailEvents={eventsField drainAfterReClose}|drainFailSecondWrite={natResult drainSecondWrite}|drainFailSecondWriteCalls={drainAfterSecondWrite.writeCalls}|drainFailSecondFlush={unitResult drainSecondFlush}|drainFailSecondFlushCalls={drainAfterSecondFlush.flushCalls}|drainFailClose={unitResult drainClose}|drainFailCloseAttempts={drainAfterClose.closeCalls}|drainFailCloseWriteCalls={drainAfterClose.writeCalls}|drainFailCloseFlushCalls={drainAfterClose.flushCalls}|drainFailCloseEvents={eventsField drainAfterClose}|drainFailPostWrite={natResult drainPostWrite}|drainFailPostFlush={unitResult drainPostFlush}|drainFailReClose={unitResult drainReClose}|drainFailReCloseAttempts={drainAfterReClose.closeCalls}")

private def partialZeroProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write w "abcd".toUTF8))
  ioAct (fake.state.modify fun s => { s with
    writePlan := [.accept 2, .accept 0, .fail "unexpected-retry"] })
  let first ← writerRun (BufferedWriter.flush w)
  let afterFirst ← ioAct fake.state.get
  ioAct (fake.state.modify fun s => { s with writePlan := [] })
  let retry ← writerRun (BufferedWriter.flush w)
  let afterRetry ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|partial-zero|first={unitResult first}|firstSubmitted={bytesField afterFirst.written}|firstWriteCalls={afterFirst.writeCalls}|firstFlushes={afterFirst.flushes}|firstEvents={eventsField afterFirst}|retry={unitResult retry}|retrySubmitted={bytesField afterRetry.written}|retryWriteCalls={afterRetry.writeCalls}|retryFlushes={afterRetry.flushes}|retryEvents={eventsField afterRetry}")

private def closeOrderProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 8
  let accepted ← writerRun (BufferedWriter.write w "bye".toUTF8)
  let pending ← ioAct fake.state.get
  let closed ← writerRun (BufferedWriter.close w)
  let after ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|close-order|write={natResult accepted}|pending={bytesField pending.written}|close={unitResult closed}|submitted={bytesField after.written}|flushes={after.flushes}|events={eventsField after}|closeAttempts={after.closeCalls}")

/-- Seven close cases: a drain that commits a prefix then fails; a drain that accepts zero with a successful
close; a drain that succeeds before the carrier flush fails; an already-stored failure followed by a failing
carrier close; a drain that accepts zero followed by a failing carrier close; a drain write failure followed by
a failing carrier close; and a carrier flush failure followed by a failing carrier close. -/
private def closeFailureProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let aFake ← newFake e { writePlan := [.accept 2, .fail "write-refused"] }
  let a ← openWriter aFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write a "abcd".toUTF8))
  let aResult ← writerRun (BufferedWriter.close a)
  let aAfter ← ioAct aFake.state.get

  let bFake ← newFake e { writePlan := [.accept 0] }
  let b ← openWriter bFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write b "abcd".toUTF8))
  let bResult ← writerRun (BufferedWriter.close b)
  let bAfter ← ioAct bFake.state.get

  let cFake ← newFake e { flushFail := some "flush-refused" }
  let c ← openWriter cFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write c "data".toUTF8))
  let cResult ← writerRun (BufferedWriter.close c)
  let cAfter ← ioAct cFake.state.get

  let dFake ← newFake e { writePlan := [.accept 2, .fail "write-refused"], closeFail := some "close-refused" }
  let d ← openWriter dFake 4
  let dStored ← writerRun (BufferedWriter.write d "abcdef".toUTF8)
  let dResult ← writerRun (BufferedWriter.close d)
  let dAfter ← ioAct dFake.state.get

  let eFake ← newFake e { writePlan := [.accept 0], closeFail := some "close-refused" }
  let eWriter ← openWriter eFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write eWriter "abcd".toUTF8))
  let eResult ← writerRun (BufferedWriter.close eWriter)
  let eAfter ← ioAct eFake.state.get

  let fFake ← newFake e { writePlan := [.fail "write-refused"], closeFail := some "close-refused" }
  let f ← openWriter fFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write f "abcd".toUTF8))
  let fResult ← writerRun (BufferedWriter.close f)
  let fPostWrite ← writerRun (BufferedWriter.write f "late".toUTF8)
  let fPostFlush ← writerRun (BufferedWriter.flush f)
  let fReClose ← writerRun (BufferedWriter.close f)
  let fAfterRepeat ← ioAct fFake.state.get

  let gFake ← newFake e { flushFail := some "flush-refused", closeFail := some "close-refused" }
  let g ← openWriter gFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write g "data".toUTF8))
  let gResult ← writerRun (BufferedWriter.close g)
  let gPostWrite ← writerRun (BufferedWriter.write g "late".toUTF8)
  let gPostFlush ← writerRun (BufferedWriter.flush g)
  let gReClose ← writerRun (BufferedWriter.close g)
  let gAfterRepeat ← ioAct gFake.state.get
  ioAct (IO.println s!"bufWriterTest|close-failure|prefix={unitResult aResult}|prefixWritten={bytesField aAfter.written}|prefixWriteCalls={aAfter.writeCalls}|prefixFlushCalls={aAfter.flushCalls}|prefixCloseAttempts={aAfter.closeCalls}|prefixEvents={eventsField aAfter}|noProgress={unitResult bResult}|noProgressWritten={bytesField bAfter.written}|noProgressWriteCalls={bAfter.writeCalls}|noProgressFlushCalls={bAfter.flushCalls}|noProgressCloseAttempts={bAfter.closeCalls}|noProgressEvents={eventsField bAfter}|flushError={unitResult cResult}|flushErrorWritten={bytesField cAfter.written}|flushErrorFlushCalls={cAfter.flushCalls}|flushErrorCloseAttempts={cAfter.closeCalls}|flushErrorEvents={eventsField cAfter}|closeErrorStored={natResult dStored}|closeError={unitResult dResult}|closeErrorWritten={bytesField dAfter.written}|closeErrorWriteCalls={dAfter.writeCalls}|closeErrorFlushCalls={dAfter.flushCalls}|closeErrorCloseAttempts={dAfter.closeCalls}|closeErrorEvents={eventsField dAfter}|noProgressCloseError={unitResult eResult}|noProgressCloseErrorWritten={bytesField eAfter.written}|noProgressCloseErrorWriteCalls={eAfter.writeCalls}|noProgressCloseErrorFlushCalls={eAfter.flushCalls}|noProgressCloseErrorAttempts={eAfter.closeCalls}|noProgressCloseErrorEvents={eventsField eAfter}|drainAndCloseFail={unitResult fResult}|drainAndCloseFailWritten={bytesField fAfterRepeat.written}|drainAndCloseFailWriteCalls={fAfterRepeat.writeCalls}|drainAndCloseFailFlushCalls={fAfterRepeat.flushCalls}|drainAndCloseFailCloseAttempts={fAfterRepeat.closeCalls}|drainAndCloseFailEvents={eventsField fAfterRepeat}|drainAndCloseFailPostWrite={natResult fPostWrite}|drainAndCloseFailPostFlush={unitResult fPostFlush}|drainAndCloseFailReClose={unitResult fReClose}|drainAndCloseFailReCloseAttempts={fAfterRepeat.closeCalls}|flushAndCloseFail={unitResult gResult}|flushAndCloseFailWritten={bytesField gAfterRepeat.written}|flushAndCloseFailWriteCalls={gAfterRepeat.writeCalls}|flushAndCloseFailFlushCalls={gAfterRepeat.flushCalls}|flushAndCloseFailCloseAttempts={gAfterRepeat.closeCalls}|flushAndCloseFailEvents={eventsField gAfterRepeat}|flushAndCloseFailPostWrite={natResult gPostWrite}|flushAndCloseFailPostFlush={unitResult gPostFlush}|flushAndCloseFailReClose={unitResult gReClose}|flushAndCloseFailReCloseAttempts={gAfterRepeat.closeCalls}")

private def closedProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 1
  let accepted ← writerRun (BufferedWriter.write w "control".toUTF8)
  let afterWrite ← ioAct fake.state.get
  let firstClose ← writerRun (BufferedWriter.close w)
  let writeAfter ← writerRun (BufferedWriter.write w "late".toUTF8)
  let flushAfter ← writerRun (BufferedWriter.flush w)
  let reClose ← writerRun (BufferedWriter.close w)
  let afterRepeat ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|closed|write={natResult accepted}|afterWrite={bytesField afterWrite.written}|writeCallsAfterWrite={afterWrite.writeCalls}|firstClose={unitResult firstClose}|writeAfter={natResult writeAfter}|flushAfter={unitResult flushAfter}|reClose={unitResult reClose}|writeCalls={afterRepeat.writeCalls}|flushCalls={afterRepeat.flushCalls}|flushes={afterRepeat.flushes}|closeAttempts={afterRepeat.closeCalls}|events={eventsField afterRepeat}")

private def overlapProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let entered ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let release ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let fake ← newFake e { parkNext := true, entered := some entered, release := some release }
  let w ← openWriter fake 4
  let first ← Task.MonadAsync.spawn (writerRun (BufferedWriter.write w "hold".toUTF8))
  awaitUnit entered
  let overlappingWrite ← writerRun (BufferedWriter.write w "late".toUTF8)
  let overlappingFlush ← writerRun (BufferedWriter.flush w)
  let overlappingClose ← writerRun (BufferedWriter.close w)
  let whileParked ← ioAct fake.state.get
  ioAct (Task.Join.resolveFirst release (LeanIn.Runtime.sharedPush e) ())
  let joined ← Task.MonadAwait.await first
  let afterRelease ← ioAct fake.state.get
  let controlFlush ← writerRun (BufferedWriter.flush w)
  let controlClose ← writerRun (BufferedWriter.close w)
  let afterControl ← ioAct fake.state.get
  ioAct (IO.println s!"bufWriterTest|overlap|write={natResult overlappingWrite}|flush={unitResult overlappingFlush}|close={unitResult overlappingClose}|whileParked={bytesField whileParked.written}|whileWriteCalls={whileParked.writeCalls}|whileFlushCalls={whileParked.flushCalls}|whileCloseCalls={whileParked.closeCalls}|first={natResult joined}|submitted={bytesField afterRelease.written}|submits={afterRelease.writes}|controlFlush={unitResult controlFlush}|controlClose={unitResult controlClose}|flushes={afterControl.flushes}|closeAttempts={afterControl.closeCalls}|events={eventsField afterControl}")

/-- A positive control write and flush exercise the detectors; then a threshold-triggered carrier write records
the accepted prefix `ab` and fails with `write-refused` in the same invocation. The failure is terminal: later
writes and flushes return it without carrier I/O, close skips drain and carrier flush and makes one
carrier-close attempt, and the writer is closed afterwards. -/
private def writeErrorProgram (e : LeanIn.Runtime.Executor 256) : Task.EAsync IO.Error Unit := do
  let fake ← newFake e {}
  let w ← openWriter fake 4
  let controlWrite ← writerRun (BufferedWriter.write w "test".toUTF8)
  let afterControlWrite ← ioAct fake.state.get
  let controlFlush ← writerRun (BufferedWriter.flush w)
  let afterControlFlush ← ioAct fake.state.get
  ioAct (fake.state.modify fun s => { s with writePlan := [.failAfter 2 "write-refused"] })
  let stored ← writerRun (BufferedWriter.write w "abcd".toUTF8)
  let afterStored ← ioAct fake.state.get
  let secondWrite ← writerRun (BufferedWriter.write w "late".toUTF8)
  let afterSecondWrite ← ioAct fake.state.get
  let secondFlush ← writerRun (BufferedWriter.flush w)
  let afterSecondFlush ← ioAct fake.state.get
  let closed ← writerRun (BufferedWriter.close w)
  let afterClose ← ioAct fake.state.get
  let reClose ← writerRun (BufferedWriter.close w)
  let afterReClose ← ioAct fake.state.get
  let postWrite ← writerRun (BufferedWriter.write w "x".toUTF8)
  let postFlush ← writerRun (BufferedWriter.flush w)
  ioAct (IO.println s!"bufWriterTest|write-error|controlWrite={natResult controlWrite}|controlWritten={bytesField afterControlWrite.written}|controlWriteCalls={afterControlWrite.writeCalls}|controlFlush={unitResult controlFlush}|controlFlushCalls={afterControlFlush.flushCalls}|controlEvents={eventsField afterControlFlush}|storedWrite={natResult stored}|storedWritten={bytesField afterStored.written}|storedWrites={afterStored.writes}|storedWriteCalls={afterStored.writeCalls}|secondWrite={natResult secondWrite}|secondWritten={bytesField afterSecondWrite.written}|secondWriteCalls={afterSecondWrite.writeCalls}|secondFlush={unitResult secondFlush}|secondFlushCalls={afterSecondFlush.flushCalls}|closeAfterStored={unitResult closed}|closeAfterStoredAttempts={afterClose.closeCalls}|closeAfterStoredWriteCalls={afterClose.writeCalls}|closeAfterStoredFlushCalls={afterClose.flushCalls}|closeAfterStoredEvents={eventsField afterClose}|reCloseAfterStored={unitResult reClose}|reCloseAfterStoredAttempts={afterReClose.closeCalls}|postCloseWrite={natResult postWrite}|postCloseFlush={unitResult postFlush}")

/-- A healthy fake control exercises the same detectors, then three fresh cases park a carrier write, flush, or
close on per-case Joins. Each parked public operation is cancelled, its release is resolved, and one zero-delay
`Runtime.runVirtual` turn runs before the sink, call counts, and events are compared to the pre-release snapshot;
every later public operation on that handle is refused with `.busy`.
-/
private def cancelParkedProgram (e : LeanIn.Runtime.Executor 256) (clock : LeanIn.Runtime.Clock) :
    Task.EAsync IO.Error Unit := do
  let controlFake ← newFake e {}
  let control ← openWriter controlFake 8
  let controlWrite ← writerRun (BufferedWriter.write control "control".toUTF8)
  let controlFlush ← writerRun (BufferedWriter.flush control)
  let controlClose ← writerRun (BufferedWriter.close control)
  let controlAfter ← ioAct controlFake.state.get

  let wEntered ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let wRelease ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let wFake ← newFake e { parkNext := true, entered := some wEntered, release := some wRelease }
  let wWriter ← openWriter wFake 4
  let wTask ← Task.MonadAsync.spawn (writerRun (BufferedWriter.write wWriter "hold".toUTF8))
  awaitUnit wEntered
  let wBefore ← ioAct wFake.state.get
  let wCancelled ← cancelAndAwait e wTask (.error cancelSentinel)
  ioAct (Task.Join.resolveFirst wRelease (LeanIn.Runtime.sharedPush e) ())
  yield0 clock
  let wTurn ← ioAct wFake.state.get
  let wWrite ← writerRun (BufferedWriter.write wWriter "late".toUTF8)
  let wFlush ← writerRun (BufferedWriter.flush wWriter)
  let wClose ← writerRun (BufferedWriter.close wWriter)
  let wAfter ← ioAct wFake.state.get

  let fEntered ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let fRelease ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let fFake ← newFake e { parkFlushNext := true, flushEntered := some fEntered, flushRelease := some fRelease }
  let fWriter ← openWriter fFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write fWriter "data".toUTF8))
  let fTask ← Task.MonadAsync.spawn (writerRun (BufferedWriter.flush fWriter))
  awaitUnit fEntered
  let fBefore ← ioAct fFake.state.get
  let fCancelled ← cancelAndAwait e fTask (.error cancelSentinel)
  ioAct (Task.Join.resolveFirst fRelease (LeanIn.Runtime.sharedPush e) ())
  yield0 clock
  let fTurn ← ioAct fFake.state.get
  let fWrite ← writerRun (BufferedWriter.write fWriter "late".toUTF8)
  let fFlush ← writerRun (BufferedWriter.flush fWriter)
  let fClose ← writerRun (BufferedWriter.close fWriter)
  let fAfter ← ioAct fFake.state.get

  let cEntered ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let cRelease ← ioAct (Task.Join.new : IO (Task.Join Unit))
  let cFake ← newFake e { parkCloseNext := true, closeEntered := some cEntered, closeRelease := some cRelease }
  let cWriter ← openWriter cFake 8
  let _ ← expectNat (← writerRun (BufferedWriter.write cWriter "data".toUTF8))
  let cTask ← Task.MonadAsync.spawn (writerRun (BufferedWriter.close cWriter))
  awaitUnit cEntered
  let cBefore ← ioAct cFake.state.get
  let cCancelled ← cancelAndAwait e cTask (.error cancelSentinel)
  ioAct (Task.Join.resolveFirst cRelease (LeanIn.Runtime.sharedPush e) ())
  yield0 clock
  let cTurn ← ioAct cFake.state.get
  let cWrite ← writerRun (BufferedWriter.write cWriter "late".toUTF8)
  let cFlush ← writerRun (BufferedWriter.flush cWriter)
  let cClose ← writerRun (BufferedWriter.close cWriter)
  let cAfter ← ioAct cFake.state.get
  ioAct (IO.println s!"bufWriterTest|cancel-parked|controlWrite={natResult controlWrite}|controlFlush={unitResult controlFlush}|controlClose={unitResult controlClose}|controlWritten={bytesField controlAfter.written}|controlWriteCalls={controlAfter.writeCalls}|controlFlushCalls={controlAfter.flushCalls}|controlCloseCalls={controlAfter.closeCalls}|controlEvents={eventsField controlAfter}|writeCaseCancelled={natResult wCancelled}|writeCaseTurnWritten={bytesField wTurn.written}|writeCaseTurnWriteCalls={wTurn.writeCalls}|writeCaseTurnFlushCalls={wTurn.flushCalls}|writeCaseTurnCloseCalls={wTurn.closeCalls}|writeCaseTurnEvents={eventsField wTurn}|writeCaseWrite={natResult wWrite}|writeCaseFlush={unitResult wFlush}|writeCaseClose={unitResult wClose}|writeCaseWrittenBefore={bytesField wBefore.written}|writeCaseWriteCallsBefore={wBefore.writeCalls}|writeCaseFlushCallsBefore={wBefore.flushCalls}|writeCaseCloseCallsBefore={wBefore.closeCalls}|writeCaseEventsBefore={eventsField wBefore}|writeCaseWritten={bytesField wAfter.written}|writeCaseWriteCalls={wAfter.writeCalls}|writeCaseFlushCalls={wAfter.flushCalls}|writeCaseCloseCalls={wAfter.closeCalls}|writeCaseEvents={eventsField wAfter}|flushCaseCancelled={unitResult fCancelled}|flushCaseTurnWritten={bytesField fTurn.written}|flushCaseTurnWriteCalls={fTurn.writeCalls}|flushCaseTurnFlushCalls={fTurn.flushCalls}|flushCaseTurnCloseCalls={fTurn.closeCalls}|flushCaseTurnEvents={eventsField fTurn}|flushCaseWrite={natResult fWrite}|flushCaseFlush={unitResult fFlush}|flushCaseClose={unitResult fClose}|flushCaseWrittenBefore={bytesField fBefore.written}|flushCaseWriteCallsBefore={fBefore.writeCalls}|flushCaseFlushCallsBefore={fBefore.flushCalls}|flushCaseCloseCallsBefore={fBefore.closeCalls}|flushCaseEventsBefore={eventsField fBefore}|flushCaseWritten={bytesField fAfter.written}|flushCaseWriteCalls={fAfter.writeCalls}|flushCaseFlushCalls={fAfter.flushCalls}|flushCaseCloseCalls={fAfter.closeCalls}|flushCaseEvents={eventsField fAfter}|closeCaseCancelled={unitResult cCancelled}|closeCaseTurnWritten={bytesField cTurn.written}|closeCaseTurnWriteCalls={cTurn.writeCalls}|closeCaseTurnFlushCalls={cTurn.flushCalls}|closeCaseTurnCloseCalls={cTurn.closeCalls}|closeCaseTurnEvents={eventsField cTurn}|closeCaseWrite={natResult cWrite}|closeCaseFlush={unitResult cFlush}|closeCaseClose={unitResult cClose}|closeCaseWrittenBefore={bytesField cBefore.written}|closeCaseWriteCallsBefore={cBefore.writeCalls}|closeCaseFlushCallsBefore={cBefore.flushCalls}|closeCaseCloseCallsBefore={cBefore.closeCalls}|closeCaseEventsBefore={eventsField cBefore}|closeCaseWritten={bytesField cAfter.written}|closeCaseWriteCalls={cAfter.writeCalls}|closeCaseFlushCalls={cAfter.flushCalls}|closeCaseCloseCalls={cAfter.closeCalls}|closeCaseEvents={eventsField cAfter}")

private def finish (mode : String) : Except IO.Error Unit → IO UInt32
  | .ok () => pure 0
  | .error err => do
      IO.eprintln s!"bufWriterTest|{mode}|error={toString err}"
      pure 1

private def run (mode : String) : IO UInt32 := do
  if mode == "cancel-parked" then
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let clock := Runtime.HarnessClock.clock hc
    let outcome : Except IO.Error Unit ← Runtime.runVirtual hc e (cancelParkedProgram e clock)
    Runtime.Io.stop
    finish mode outcome
  else
    let program? : Option (LeanIn.Runtime.Executor 256 → Task.EAsync IO.Error Unit) :=
      match mode with
      | "threshold" => some thresholdProgram
      | "zero-threshold" => some zeroThresholdProgram
      | "flush" => some flushProgram
      | "flush-error" => some flushErrorProgram
      | "partial-zero" => some partialZeroProgram
      | "close-order" => some closeOrderProgram
      | "close-failure" => some closeFailureProgram
      | "closed" => some closedProgram
      | "overlap" => some overlapProgram
      | "write-error" => some writeErrorProgram
      | _ => none
    match program? with
    | none =>
        IO.eprintln s!"bufWriterTest: unknown mode {mode}"
        pure 2
    | some program =>
        let e ← Sched.Executor.new LeanIn.Task.Item 256 1
        let outcome : Except IO.Error Unit ← Runtime.run e (program e)
        Runtime.Io.stop
        finish mode outcome

public def main (args : List String) : IO UInt32 :=
  match args with
  | [mode] => run mode
  | _ => do
      IO.eprintln "usage: bufWriterTest <threshold|zero-threshold|flush|flush-error|partial-zero|close-order|close-failure|closed|overlap|write-error|cancel-parked>"
      pure 2
