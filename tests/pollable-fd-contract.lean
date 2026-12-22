module

import LeanIn
import LeanIn.Runtime.Io

/-!
# Pollable descriptor source contract caller

A standalone LeanIn caller compiled and linked by `tests/pollable-fd-contract.sh`. `main` dispatches the
fixture's public scenario modes `PF1` through `PF8`. Each scenario uses only public `LeanIn.Runtime.Io`
operations (plus public `Runtime` loop/executor helpers in `PF8`), coordinates with a same-process local peer
through marker files in a temporary directory, and prints one `record:pollablefd|case=PF<n>|...|done=1`
line. The shell fixture owns all assertions and comparisons.
-/

open LeanIn
open LeanIn.Runtime
open LeanIn.Runtime.Io

namespace PollableFdContract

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

private def optNatText : Option Nat → String
  | some n => toString n
  | none => "none"

private def emptyReady : IoReady :=
  { readable := false, writable := false, disconnect := false, prioritized := false }

private def ioKind : IO.Error → String
  | .userError _ => "userError"
  | _ => "other"

private def ioMessage : IO.Error → String
  | .userError m => oneLine m
  | other => oneLine (toString other)

private def ioOutcomeName {α : Type} : Except IO.Error α → String
  | .ok _ => "ok"
  | .error e => "error:" ++ ioKind e

private def ioMessageOf {α : Type} : Except IO.Error α → String
  | .ok _ => "none"
  | .error e => ioMessage e

private def isBusyOf {α : Type} : Except IO.Error α → String
  | .ok _ => "no"
  | .error e => yesNo (LeanIn.Runtime.Io.isIoSourceBusy e)

private def isClosedBeforeOf {α : Type} : Except IO.Error α → String
  | .ok _ => "no"
  | .error e => yesNo (LeanIn.Runtime.Io.isIoSourceClosedBeforeCompletion e)

private def isLoopGoneOf {α : Type} : Except IO.Error α → String
  | .ok _ => "no"
  | .error e => yesNo (LeanIn.Runtime.Io.isLoopGone e)

private def readyReadableOf : Except IO.Error IoReady → String
  | .ok r => yesNo r.readable
  | .error _ => "none"

private def readyWritableOf : Except IO.Error IoReady → String
  | .ok r => yesNo r.writable
  | .error _ => "none"

private def bytesOfOption {ε : Type} : Except ε (Option ByteArray) → ByteArray
  | .ok (some b) => b
  | _ => ByteArray.empty

private def eofWord {ε : Type} : Except ε (Option ByteArray) → String
  | .ok none => "yes"
  | .ok (some _) => "no"
  | .error _ => "error"

private def acceptedOf {ε : Type} : Except ε Nat → Nat
  | .ok n => n
  | .error _ => 0

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

private def captureE {ε ε' α : Type} (a : Task.EAsync ε α) :
    Task.EAsync ε' (Except ε α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def awaitJoin {α : Type} (j : Task.Join α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync ⟨fun k ctx => do
    match ← Task.Join.value? j with
    | some v => k v ctx
    | none => Task.Join.onReady j ctx k⟩

private def newGate : Task.EAsync IO.Error (Task.Join Unit) :=
  ioAct (Task.Join.new : IO (Task.Join Unit))

private def makeCallback {α : Type} (e : Runtime.Executor 256) (gate : Task.Join Unit)
    (count : Std.Mutex Nat) (result : Std.Mutex (Option (Except IO.Error α))) :
    Except IO.Error α → IO Unit := fun r => do
  count.atomically do modify (fun n => n + 1)
  result.atomically do set (some r)
  let _ ← Task.Join.resolveFirst? gate (Runtime.sharedPush e) ()
  pure ()

private def readCount (count : Std.Mutex Nat) : Task.EAsync IO.Error Nat :=
  ioAct (count.atomically do pure (← get))

private def readResult {α : Type} (result : Std.Mutex (Option (Except IO.Error α))) :
    Task.EAsync IO.Error (Option (Except IO.Error α)) :=
  ioAct (result.atomically do pure (← get))

private def writeMarker (dir name : String) : Task.EAsync IO.Error Unit := do
  ioAct (IO.FS.writeFile ⟨dir ++ "/" ++ name⟩ "1\n")

private def subjectFailurePrefix : String := "pollable-fd subject operation failed: "

private def mustIO {α : Type} : Except IO.Error α → Task.EAsync IO.Error α
  | .ok v => pure v
  | .error e => throw (.userError (subjectFailurePrefix ++ ioMessage e))

private def mustOpt {α : Type} (o : Option (Except IO.Error α)) : Task.EAsync IO.Error α := do
  match o with
  | some r => mustIO r
  | none => throw (.userError "missing completion result")

private def reportRunError (caseId : String) (err : IO.Error) : IO UInt32 := do
  let msg := ioMessage err
  sayStderr s!"{caseId} error: {msg}"
  if msg.startsWith subjectFailurePrefix then pure 1 else pure 2

/-! ## PF1 — owned adoption, raw-fd accessor, concurrent close, close-once, EBADF class -/

private def pf1Program (dir : String) (fd : Nat) : Task.EAsync IO.Error Unit := do
  let adoptR ← captureE (IoSource.adopt fd)
  let s ← mustIO adoptR
  let rawFd ← ioAct (IoSource.rawFd? s)
  let h1 ← Task.EAsync.ofAsync (Task.Async.spawn (captureE (IoSource.close s)))
  let h2 ← Task.EAsync.ofAsync (Task.Async.spawn (captureE (IoSource.close s)))
  let c1 ← Task.MonadAwait.await h1
  let c2 ← Task.MonadAwait.await h2
  let again ← captureE (IoSource.close s)
  let closedRawFd ← ioAct (IoSource.rawFd? s)
  let isClosed ← ioAct (IoSource.isClosed s)
  writeMarker dir "pf1_closed"
  let readoptR ← captureE (IoSource.adopt fd)
  let badR ← captureE (IoSource.adopt 2000000000)
  ioAct (say (s!"record:pollablefd|case=PF1|fd={fd}|rawFd={optNatText rawFd}" ++
    s!"|adoptOutcome={ioOutcomeName adoptR}|adoptMessage={ioMessageOf adoptR}" ++
    s!"|closedRawFd={optNatText closedRawFd}|isClosed={yesNo isClosed}" ++
    s!"|concurrentClose1={ioOutcomeName c1}|concurrentClose2={ioOutcomeName c2}" ++
    s!"|secondClose={ioOutcomeName again}" ++
    s!"|readoptOutcome={ioOutcomeName readoptR}|readoptMessage={ioMessageOf readoptR}" ++
    s!"|badFdOutcome={ioOutcomeName badR}|badFdMessage={ioMessageOf badR}|done=1"))

private def runPF1 (dir : String) (fd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf1Program dir fd)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF1" err

/-! ## PF2 — borrowed registration, local invalid-fd refusals, regular-file EPERM, no consumption -/

private def pf2Program (dir : String) (fd fileFd : Nat) : Task.EAsync IO.Error Unit := do
  let reg1 ← captureE (IoSource.register fd)
  let s1 ← mustIO reg1
  let raw1 ← ioAct (IoSource.rawFd? s1)
  let close1 ← captureE (IoSource.close s1)
  let closedRaw1 ← ioAct (IoSource.rawFd? s1)
  let reg2 ← captureE (IoSource.register fd)
  let s2 ← mustIO reg2
  let raw2 ← ioAct (IoSource.rawFd? s2)
  let h ← Task.EAsync.ofAsync (Task.Async.spawn (captureE (IoSource.waitReady s2 true false)))
  let armedClose ← captureE (IoSource.close s2)
  let armedPending ← Task.MonadAwait.await h
  writeMarker dir "pf2_write"
  let reg3 ← captureE (IoSource.register fd)
  let s3 ← mustIO reg3
  let readR ← captureE (IoSource.read s3 16)
  let b := bytesOfOption readR
  let close3 ← captureE (IoSource.close s3)
  let advInvalid ← captureE (IoSource.adopt (2 ^ 31))
  let regInvalid ← captureE (IoSource.register (2 ^ 31))
  let advHuge ← captureE (IoSource.adopt (2 ^ 31 + 7))
  let regHuge ← captureE (IoSource.register (2 ^ 31 + 7))
  let regFile1 ← captureE (IoSource.register fileFd)
  let regFile2 ← captureE (IoSource.register fileFd)
  let advFile ← captureE (IoSource.adopt fileFd)
  let advFile2 ← captureE (IoSource.adopt fileFd)
  ioAct (say (s!"record:pollablefd|case=PF2|fd={fd}|fileFd={fileFd}" ++
    s!"|register1Outcome={ioOutcomeName reg1}|register1RawFd={optNatText raw1}" ++
    s!"|close1Outcome={ioOutcomeName close1}|closedRawFd={optNatText closedRaw1}" ++
    s!"|reregisterOutcome={ioOutcomeName reg2}|reregisterRawFd={optNatText raw2}" ++
    s!"|armedPendingOutcome={ioOutcomeName armedPending}" ++
    s!"|armedPendingMessage={ioMessageOf armedPending}" ++
    s!"|armedCloseOutcome={ioOutcomeName armedClose}" ++
    s!"|adoptInvalidOutcome={ioOutcomeName advInvalid}" ++
    s!"|adoptInvalidMessage={ioMessageOf advInvalid}" ++
    s!"|registerInvalidOutcome={ioOutcomeName regInvalid}" ++
    s!"|registerInvalidMessage={ioMessageOf regInvalid}" ++
    s!"|adoptHugeOutcome={ioOutcomeName advHuge}|adoptHugeMessage={ioMessageOf advHuge}" ++
    s!"|registerHugeOutcome={ioOutcomeName regHuge}|registerHugeMessage={ioMessageOf regHuge}" ++
    s!"|registerFileOutcome={ioOutcomeName regFile1}|registerFileMessage={ioMessageOf regFile1}" ++
    s!"|registerFileAgainOutcome={ioOutcomeName regFile2}" ++
    s!"|registerFileAgainMessage={ioMessageOf regFile2}" ++
    s!"|adoptFileOutcome={ioOutcomeName advFile}|adoptFileMessage={ioMessageOf advFile}" ++
    s!"|readoptFileOutcome={ioOutcomeName advFile2}|readoptFileMessage={ioMessageOf advFile2}" ++
    s!"|readBackHex={hexField b}|readBackLen={b.size}" ++
    s!"|close3Outcome={ioOutcomeName close3}|done=1"))

private def runPF2 (dir : String) (fd fileFd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf2Program dir fd fileFd)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF2" err

/-! ## PF3 — readiness validation, one-shot waits, re-arm after drain, withdrawal without consumption -/

private def pf3Program (e : Runtime.Executor 256) (dir : String) (fd : Nat) :
    Task.EAsync IO.Error Unit := do
  let s ← mustIO (← captureE (IoSource.adopt fd))
  let rawFd ← ioAct (IoSource.rawFd? s)
  let invalidR ← captureE (IoSource.waitReady s false false)
  writeMarker dir "pf3_arm1"
  let ready1 ← captureE (IoSource.waitReady s true false)
  let read1 ← captureE (IoSource.read s 1)
  let b1 := bytesOfOption read1
  writeMarker dir "pf3_arm2"
  let completedCountRef ← ioAct (Std.Mutex.new (0 : Nat))
  let completedResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error IoReady)))
  let completedGate ← newGate
  let _completedWithdraw ← ioAct (IoSource.waitReadyWithdrawable s true false
    (makeCallback e completedGate completedCountRef completedResult))
  let _ ← awaitJoin completedGate
  let ready2 := (← readResult completedResult).getD (.ok emptyReady)
  let completedCount ← readCount completedCountRef
  writeMarker dir "pf3_ready2"
  let read2 ← captureE (IoSource.read s 1)
  let b2 := bytesOfOption read2
  let wCount ← ioAct (Std.Mutex.new (0 : Nat))
  let wResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error IoReady)))
  let wGate ← newGate
  let wAction ← ioAct (IoSource.waitReadyWithdrawable s true false
    (makeCallback e wGate wCount wResult))
  let _ ← ioAct wAction
  writeMarker dir "pf3_fresh_arm"
  let ready3 ← captureE (IoSource.waitReady s true false)
  writeMarker dir "pf3_ready3"
  let read3 ← captureE (IoSource.read s 1)
  let b3 := bytesOfOption read3
  let wSeen ← readCount wCount
  let closeR ← captureE (IoSource.close s)
  ioAct (say (s!"record:pollablefd|case=PF3|fd={fd}|rawFd={optNatText rawFd}" ++
    s!"|invalidOutcome={ioOutcomeName invalidR}|invalidMessage={ioMessageOf invalidR}" ++
    s!"|ready1Readable={readyReadableOf ready1}|ready1Writable={readyWritableOf ready1}" ++
    s!"|read1Hex={hexField b1}|read2Hex={hexField b2}" ++
    s!"|ready2Readable={readyReadableOf ready2}|ready2Writable={readyWritableOf ready2}" ++
    s!"|completedResumeCount={completedCount}" ++
    s!"|withdrawResumeCount={wSeen}" ++
    s!"|ready3Readable={readyReadableOf ready3}|ready3Writable={readyWritableOf ready3}" ++
    s!"|read3Hex={hexField b3}|close={ioOutcomeName closeR}|done=1"))

private def runPF3 (dir : String) (fd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf3Program e dir fd)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF3" err

/-! ## PF4 — withdrawable wait completion, idempotent withdrawal, dropped late completion -/

private def pf4Program (e : Runtime.Executor 256) (dir : String) (fd1 fd2 : Nat) :
    Task.EAsync IO.Error Unit := do
  let s1 ← mustIO (← captureE (IoSource.adopt fd1))
  let s2 ← mustIO (← captureE (IoSource.adopt fd2))
  let raw1 ← ioAct (IoSource.rawFd? s1)
  let raw2 ← ioAct (IoSource.rawFd? s2)
  let c1 ← ioAct (Std.Mutex.new (0 : Nat))
  let r1 ← ioAct (Std.Mutex.new (none : Option (Except IO.Error IoReady)))
  let g1 ← newGate
  let w1 ← ioAct (IoSource.waitReadyWithdrawable s1 true false (makeCallback e g1 c1 r1))
  writeMarker dir "pf4_arm1"
  let _ ← awaitJoin g1
  let ready1 := (← readResult r1).getD (.ok emptyReady)
  let count1 ← readCount c1
  let _ ← ioAct w1
  let afterWithdraw1 ← readCount c1
  let _ ← ioAct w1
  let afterWithdrawAgain1 ← readCount c1

  let c2 ← ioAct (Std.Mutex.new (0 : Nat))
  let r2 ← ioAct (Std.Mutex.new (none : Option (Except IO.Error IoReady)))
  let g2 ← newGate
  let w2 ← ioAct (IoSource.waitReadyWithdrawable s2 true false (makeCallback e g2 c2 r2))
  let _ ← ioAct w2
  let beforeLate2 ← readCount c2
  writeMarker dir "pf4_late_arm"
  let fresh2 ← captureE (IoSource.waitReady s2 true false)
  let afterLate2 ← readCount c2
  let _ ← ioAct w2
  let afterAgain2 ← readCount c2
  let close1 ← captureE (IoSource.close s1)
  let close2 ← captureE (IoSource.close s2)
  ioAct (say (s!"record:pollablefd|case=PF4|fd1={fd1}|rawFd1={optNatText raw1}" ++
    s!"|fd2={fd2}|rawFd2={optNatText raw2}" ++
    s!"|ready1Readable={readyReadableOf ready1}|resumeCount1={count1}" ++
    s!"|resumeAfterWithdraw1={afterWithdraw1}|withdrawAgainCount1={afterWithdrawAgain1}" ++
    s!"|resumeCount2BeforeLate={beforeLate2}" ++
    s!"|freshReady2Readable={readyReadableOf fresh2}" ++
    s!"|resumeCount2AfterLate={afterLate2}|withdrawAgainCount2={afterAgain2}" ++
    s!"|close1={ioOutcomeName close1}|close2={ioOutcomeName close2}|done=1"))

private def runPF4 (dir : String) (fd1 fd2 : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf4Program e dir fd1 fd2)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF4" err

/-! ## PF5 — one-shot read: validation, busy, short read, no read-ahead, EOF -/

private def pf5Program (e : Runtime.Executor 256) (dir : String) (fd : Nat) :
    Task.EAsync IO.Error Unit := do
  let s ← mustIO (← captureE (IoSource.adopt fd))
  let rawFd ← ioAct (IoSource.rawFd? s)
  let zeroR ← captureE (IoSource.read s 0)
  let maxR ← captureE (IoSource.read s (IoSource.maxReadSize + 1))
  let busyCount ← ioAct (Std.Mutex.new (0 : Nat))
  let busyResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error (Option ByteArray))))
  let busyGate ← newGate
  let busyWithdraw ← ioAct (IoSource.readWithdrawable s 1
    (makeCallback e busyGate busyCount busyResult))
  let busyR ← captureE (IoSource.read s 1)
  let _ ← ioAct busyWithdraw
  writeMarker dir "pf5_short_arm"
  let shortR ← captureE (IoSource.read s 10)
  let shortB := bytesOfOption shortR
  writeMarker dir "pf5_four_arm"
  let fourR ← captureE (IoSource.read s 10)
  let fourB := bytesOfOption fourR
  writeMarker dir "pf5_two_arm"
  let normalCountRef ← ioAct (Std.Mutex.new (0 : Nat))
  let normalResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error (Option ByteArray))))
  let normalGate ← newGate
  let _normalWithdraw ← ioAct (IoSource.readWithdrawable s 10
    (makeCallback e normalGate normalCountRef normalResult))
  let _ ← awaitJoin normalGate
  let twoR : Except IO.Error (Option ByteArray) := (← readResult normalResult).getD (.ok none)
  let twoB := bytesOfOption twoR
  let normalSeen ← readCount normalCountRef
  writeMarker dir "pf5_eof"
  let eofR ← captureE (IoSource.read s 10)
  let busySeen ← readCount busyCount
  let closeR ← captureE (IoSource.close s)
  ioAct (say (s!"record:pollablefd|case=PF5|fd={fd}|rawFd={optNatText rawFd}" ++
    s!"|sizeZeroOutcome={ioOutcomeName zeroR}|sizeZeroMessage={ioMessageOf zeroR}" ++
    s!"|sizeMaxOutcome={ioOutcomeName maxR}|sizeMaxMessage={ioMessageOf maxR}" ++
    s!"|busyOutcome={ioOutcomeName busyR}|busyMessage={ioMessageOf busyR}" ++
    s!"|busyIsBusy={isBusyOf busyR}|busyWithdrawResumeCount={busySeen}" ++
    s!"|normalReadResumeCount={normalSeen}" ++
    s!"|shortHex={hexField shortB}|shortLen={shortB.size}" ++
    s!"|fourHex={hexField fourB}|fourLen={fourB.size}" ++
    s!"|twoHex={hexField twoB}|twoLen={twoB.size}" ++
    s!"|eof={eofWord eofR}|close={ioOutcomeName closeR}|done=1"))

private def runPF5 (dir : String) (fd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf5Program e dir fd)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF5" err

/-! ## PF6 — one-shot write: byte identity, zero length, withdrawable write, withdrawn, EPIPE -/

private def pf6Program (e : Runtime.Executor 256) (dir : String) (fd : Nat) :
    Task.EAsync IO.Error Unit := do
  let s ← mustIO (← captureE (IoSource.adopt fd))
  let rawFd ← ioAct (IoSource.rawFd? s)
  let payload1 := "write-payload-0123456789".toUTF8
  let w1 ← captureE (IoSource.write s payload1)
  let accepted1 := acceptedOf w1
  writeMarker dir "pf6_written"
  let zeroR ← captureE (IoSource.write s ByteArray.empty)
  let zeroAccepted := acceptedOf zeroR
  writeMarker dir "pf6_zero_written"
  let zeroRead ← captureE (IoSource.read s 16)
  let zeroReadB := bytesOfOption zeroRead

  let payload2 := "wd-payload-abcdef".toUTF8
  let wdCount ← ioAct (Std.Mutex.new (0 : Nat))
  let wdResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let wdGate ← newGate
  let wdWithdraw ← ioAct (IoSource.writeWithdrawable s payload2
    (makeCallback e wdGate wdCount wdResult))
  let _ ← awaitJoin wdGate
  let wdR := (← readResult wdResult).getD (.ok 0)
  let wdSeen ← readCount wdCount
  let _ ← ioAct wdWithdraw
  let wdSeenAfterWithdraw ← readCount wdCount
  writeMarker dir "pf6_wd_done"

  let wd2Count ← ioAct (Std.Mutex.new (0 : Nat))
  let wd2Result ← ioAct (Std.Mutex.new (none : Option (Except IO.Error Nat)))
  let wd2Gate ← newGate
  let wd2Withdraw ← ioAct (IoSource.writeWithdrawable s ByteArray.empty
    (makeCallback e wd2Gate wd2Count wd2Result))
  let _ ← ioAct wd2Withdraw
  writeMarker dir "pf6_epipe_arm"
  let eofRead ← captureE (IoSource.read s 1)
  let withdrawnSeen ← readCount wd2Count
  let epipeR ← captureE (IoSource.write s "after-peer-close".toUTF8)
  let closeR ← captureE (IoSource.close s)
  ioAct (say (s!"record:pollablefd|case=PF6|fd={fd}|rawFd={optNatText rawFd}" ++
    s!"|sent1Hex={hexBytes payload1}|sent1Len={payload1.size}|accepted1={accepted1}" ++
    s!"|zeroAccepted={zeroAccepted}" ++
    s!"|zeroReadHex={hexField zeroReadB}|zeroReadLen={zeroReadB.size}" ++
    s!"|wdSentHex={hexBytes payload2}|wdSentLen={payload2.size}|wdAccepted={acceptedOf wdR}" ++
    s!"|wdResumeCount={wdSeen}|wdResumeAfterWithdraw={wdSeenAfterWithdraw}" ++
    s!"|withdrawnResumeCount={withdrawnSeen}" ++
    s!"|epipeReadEof={eofWord eofRead}|epipeOutcome={ioOutcomeName epipeR}" ++
    s!"|epipeMessage={ioMessageOf epipeR}|close={ioOutcomeName closeR}|done=1"))

private def runPF6 (dir : String) (fd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf6Program e dir fd)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF6" err

/-! ## PF7 — close settles pending read/readiness, closed refusals, idempotent close -/

private def pf7Program (e : Runtime.Executor 256) (fd : Nat) :
    Task.EAsync IO.Error Unit := do
  let s1 ← mustIO (← captureE (IoSource.register fd))
  let initialRawFd ← ioAct (IoSource.rawFd? s1)
  let rpCount ← ioAct (Std.Mutex.new (0 : Nat))
  let rpResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error (Option ByteArray))))
  let rpGate ← newGate
  let _rpAction ← ioAct (IoSource.readWithdrawable s1 8
    (makeCallback e rpGate rpCount rpResult))
  let readClose ← captureE (IoSource.close s1)
  let _ ← awaitJoin rpGate
  let rpR := (← readResult rpResult).getD (.ok none)
  let rpSeen ← readCount rpCount
  let closedRawFd ← ioAct (IoSource.rawFd? s1)
  let closedIsClosed ← ioAct (IoSource.isClosed s1)
  let closedWait ← captureE (IoSource.waitReady s1 true false)
  let closedRead ← captureE (IoSource.read s1 1)
  let closedWrite ← captureE (IoSource.write s1 "x".toUTF8)
  let secondClose ← captureE (IoSource.close s1)

  let s2 ← mustIO (← captureE (IoSource.register fd))
  let wpCount ← ioAct (Std.Mutex.new (0 : Nat))
  let wpResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error IoReady)))
  let wpGate ← newGate
  let _wpAction ← ioAct (IoSource.waitReadyWithdrawable s2 true false
    (makeCallback e wpGate wpCount wpResult))
  let waitClose ← captureE (IoSource.close s2)
  let _ ← awaitJoin wpGate
  let wpR := (← readResult wpResult).getD (.ok emptyReady)
  let wpSeen ← readCount wpCount

  let s3 ← mustIO (← captureE (IoSource.register fd))
  let wdCount ← ioAct (Std.Mutex.new (0 : Nat))
  let wdResult ← ioAct (Std.Mutex.new (none : Option (Except IO.Error IoReady)))
  let wdGate ← newGate
  let wdAction ← ioAct (IoSource.waitReadyWithdrawable s3 true false
    (makeCallback e wdGate wdCount wdResult))
  let _ ← ioAct wdAction
  let wdClose ← captureE (IoSource.close s3)
  let wdSeen ← readCount wdCount
  ioAct (say (s!"record:pollablefd|case=PF7|fd={fd}|initialRawFd={optNatText initialRawFd}" ++
    s!"|readPendingOutcome={ioOutcomeName rpR}|readPendingMessage={ioMessageOf rpR}" ++
    s!"|readPendingIsClosedBefore={isClosedBeforeOf rpR}|readPendingCount={rpSeen}" ++
    s!"|readCloseOutcome={ioOutcomeName readClose}" ++
    s!"|closedRawFd={optNatText closedRawFd}|closedIsClosed={yesNo closedIsClosed}" ++
    s!"|closedWaitOutcome={ioOutcomeName closedWait}|closedWaitMessage={ioMessageOf closedWait}" ++
    s!"|closedReadOutcome={ioOutcomeName closedRead}|closedReadMessage={ioMessageOf closedRead}" ++
    s!"|closedWriteOutcome={ioOutcomeName closedWrite}|closedWriteMessage={ioMessageOf closedWrite}" ++
    s!"|secondClose={ioOutcomeName secondClose}" ++
    s!"|waitPendingOutcome={ioOutcomeName wpR}|waitPendingMessage={ioMessageOf wpR}" ++
    s!"|waitPendingCount={wpSeen}|waitCloseOutcome={ioOutcomeName waitClose}" ++
    s!"|withdrawnResumeCount={wdSeen}|withdrawnCloseOutcome={ioOutcomeName wdClose}|done=1"))

private def runPF7 (fd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ←
    try Runtime.run e (pf7Program e fd)
    catch err => pure (.error err)
  Runtime.Io.stop
  match outcome with
  | .ok () => pure 0
  | .error err => reportRunError "PF7" err

/-! ## PF8 — carrier-loop binding, teardown ownership split, released-loop refusal -/

private structure PF8Obs where
  owned : IoSource
  borrowed : IoSource
  ownFd : Nat
  borrowFd : Nat
  fileFd : Nat
  ownRawFdOpen : Option Nat
  borrowRawFdOpen : Option Nat
  ownReadyReadable : String
  ownReadHex : String
  ownReadLen : Nat
  ownSentHex : String
  ownSentLen : Nat
  ownWriteCount : Nat
  borrowReadyReadable : String
  borrowReadHex : String
  borrowReadLen : Nat
  borrowSentHex : String
  borrowSentLen : Nat
  borrowWriteCount : Nat

private def pf8FirstProgram (dir : String) (ownFd borrowFd fileFd : Nat) :
    Task.EAsync IO.Error PF8Obs := do
  let ownS ← mustIO (← captureE (IoSource.adopt ownFd))
  let borS ← mustIO (← captureE (IoSource.register borrowFd))
  let ownRaw ← ioAct (IoSource.rawFd? ownS)
  let borRaw ← ioAct (IoSource.rawFd? borS)
  writeMarker dir "pf8_own_arm"
  let ownReady ← captureE (IoSource.waitReady ownS true false)
  let ownRead ← captureE (IoSource.read ownS 16)
  let ownReadB := bytesOfOption ownRead
  let ownReply := "OWNREPLY".toUTF8
  let ownWrite ← captureE (IoSource.write ownS ownReply)
  writeMarker dir "pf8_own_written"
  writeMarker dir "pf8_borrow_arm"
  let borReady ← captureE (IoSource.waitReady borS true false)
  let borRead ← captureE (IoSource.read borS 16)
  let borReadB := bytesOfOption borRead
  let borReply := "BORREPLY".toUTF8
  let borWrite ← captureE (IoSource.write borS borReply)
  writeMarker dir "pf8_borrow_written"
  pure { owned := ownS, borrowed := borS, ownFd := ownFd, borrowFd := borrowFd, fileFd := fileFd,
         ownRawFdOpen := ownRaw, borrowRawFdOpen := borRaw,
         ownReadyReadable := readyReadableOf ownReady,
         ownReadHex := hexField ownReadB, ownReadLen := ownReadB.size,
         ownSentHex := hexBytes ownReply, ownSentLen := ownReply.size,
         ownWriteCount := acceptedOf ownWrite,
         borrowReadyReadable := readyReadableOf borReady,
         borrowReadHex := hexField borReadB, borrowReadLen := borReadB.size,
         borrowSentHex := hexBytes borReply, borrowSentLen := borReply.size,
         borrowWriteCount := acceptedOf borWrite }

private def pf8SecondProgram (dir : String) (obs : PF8Obs) :
    Task.EAsync IO.Error Unit := do
  let released ← captureE (IoSource.waitReady obs.owned true false)
  let teardownRaw ← ioAct (IoSource.rawFd? obs.owned)
  let teardownClosed ← ioAct (IoSource.isClosed obs.owned)
  let readopt ← captureE (IoSource.adopt obs.ownFd)
  let fileProbe ← captureE (IoSource.register obs.fileFd)
  let rereg ← captureE (IoSource.register obs.borrowFd)
  let s ← mustIO rereg
  let reregRaw ← ioAct (IoSource.rawFd? s)
  writeMarker dir "pf8_reregistered"
  let reregClose ← captureE (IoSource.close s)
  ioAct (say (s!"record:pollablefd|case=PF8|ownFd={obs.ownFd}|borrowFd={obs.borrowFd}" ++
    s!"|fileFd={obs.fileFd}|ownRawFdOpen={optNatText obs.ownRawFdOpen}" ++
    s!"|borrowRawFdOpen={optNatText obs.borrowRawFdOpen}" ++
    s!"|ownReadyReadable={obs.ownReadyReadable}" ++
    s!"|ownReadHex={obs.ownReadHex}|ownReadLen={obs.ownReadLen}" ++
    s!"|ownSentHex={obs.ownSentHex}|ownSentLen={obs.ownSentLen}|ownWriteCount={obs.ownWriteCount}" ++
    s!"|borrowReadyReadable={obs.borrowReadyReadable}" ++
    s!"|borrowReadHex={obs.borrowReadHex}|borrowReadLen={obs.borrowReadLen}" ++
    s!"|borrowSentHex={obs.borrowSentHex}|borrowSentLen={obs.borrowSentLen}" ++
    s!"|borrowWriteCount={obs.borrowWriteCount}" ++
    s!"|teardownOwnRawFd={optNatText teardownRaw}|teardownOwnIsClosed={yesNo teardownClosed}" ++
    s!"|releasedOutcome={ioOutcomeName released}|releasedMessage={ioMessageOf released}" ++
    s!"|releasedIsLoopGone={isLoopGoneOf released}" ++
    s!"|readoptOutcome={ioOutcomeName readopt}|readoptMessage={ioMessageOf readopt}" ++
    s!"|fileProbeOutcome={ioOutcomeName fileProbe}|fileProbeMessage={ioMessageOf fileProbe}" ++
    s!"|reregisterOutcome={ioOutcomeName rereg}|reregisterRawFd={optNatText reregRaw}" ++
    s!"|reregisterClose={ioOutcomeName reregClose}|done=1"))

private def runPF8 (dir : String) (ownFd borrowFd fileFd : Nat) : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let first : Except IO.Error PF8Obs ←
    try
      Runtime.withCarrierLoop fun lp => do
        match ← Runtime.runOn lp e (pf8FirstProgram dir ownFd borrowFd fileFd) with
        | .ok obs => pure (.ok obs)
        | .error err => pure (.error err)
    catch err => pure (.error err)
  match first with
  | .error err => reportRunError "PF8 first loop" err
  | .ok obs =>
      IO.FS.writeFile ⟨dir ++ "/pf8_teardown"⟩ "1\n"
      let second : Except IO.Error Unit ←
        try
          Runtime.withCarrierLoop fun lp => do
            match ← Runtime.runOn lp e (pf8SecondProgram dir obs) with
            | .ok () => pure (.ok ())
            | .error err => pure (.error err)
        catch err => pure (.error err)
      Runtime.Io.stop
      match second with
      | .ok () => pure 0
      | .error err => reportRunError "PF8 second loop" err

end PollableFdContract

open PollableFdContract

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["PF1", dir, fd] => runPF1 dir ((fd.toNat?.getD 0))
  | ["PF2", dir, fd, fileFd] => runPF2 dir ((fd.toNat?.getD 0)) ((fileFd.toNat?.getD 0))
  | ["PF3", dir, fd] => runPF3 dir ((fd.toNat?.getD 0))
  | ["PF4", dir, fd1, fd2] => runPF4 dir ((fd1.toNat?.getD 0)) ((fd2.toNat?.getD 0))
  | ["PF5", dir, fd] => runPF5 dir ((fd.toNat?.getD 0))
  | ["PF6", dir, fd] => runPF6 dir ((fd.toNat?.getD 0))
  | ["PF7", _dir, fd] => runPF7 ((fd.toNat?.getD 0))
  | ["PF8", dir, ownFd, borrowFd, fileFd] =>
      runPF8 dir ((ownFd.toNat?.getD 0)) ((borrowFd.toNat?.getD 0)) ((fileFd.toNat?.getD 0))
  | _ =>
      sayStderr "usage: pollable-fd-contract PF1..PF8 <dir> <fds...>"
      pure 2
