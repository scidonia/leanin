module

public import Std

import LeanIn
import LeanIn.Net.Pipe

public section

/-!
# Driver modes for the self-stdio surface

`lake exe controls --self-stdio <SS5|SS6|SS7|SS8>` exercises the adopted process standard streams through
the public `LeanIn.Runtime.selfStdout`/`selfStdin` names and the `LeanIn.Net.Pipe.connectedStream` record.
Each scenario prints one `record:selfstdio|case=<id>|...` line on stdout, using `|`-separated named fields.
Exit 0 means the mode's assertions held, exit 1 means a scenario assertion failed, and exit 2 means a setup
premise (usage, or an unreadable detector input) could not be established.

The modes are:

* `SS5` — four concurrent carrier tasks each send eight whole tokens through `selfStdout`. Every send is one
  `W<writer>:<seq>:<16-char payload>:END\n` payload, flushed as its own send; the record names the writer and
  send counts and each writer's completed sequence order (`writer0Order`, ...). The payload is
  `p<writer>s<seq>` right-padded with `.` to 16 characters, so a whole-send detector can decide integrity per
  token.
* `SS6` — the parent side (`--self-stdio SS6`) adopts `selfStdout` and sends one line
  `SS6-PARENT-PAYLOAD-0123456789abcdef\n`; its record carries `role=parent|sent=<hex>|sentBytes=<n>|written=<n>`.
  Its stdout is meant to be piped into a second process running the reader side (`--self-stdio SS6-read`),
  which adopts `selfStdin`, reads until end of stream through the record's `read`, and prints
  `role=reader|read=<hex>|readBytes=<n>|chunks=<n>|recvPresent=<yes|no>`. The reader's `read` includes the
  parent's subsequent `record:` line because the parent's record travels down the same stdout pipe; the
  fixture binds the child's read bytes to the parent's sent bytes with the parent's `sent` hex as the prefix.
* `SS7` — the lazy-adoption diagnostics, with two variants under the same detector. The detector reads
  `/proc/self/fdinfo/1` through `IO.FS` and parses the `flags:` field, testing the `O_NONBLOCK` bit (octal
  `0o4000`): adoption sets the shared open file description nonblocking. `--self-stdio SS7` (or
  `--self-stdio SS7 untouched`) never touches the self-stdio surface and records `variant=untouched` with
  `flagsBefore`/`flagsAfter` and `nonblockBefore`/`nonblockAfter`; `--self-stdio SS7 adopted` first probes
  the no-carrier refusal on the main thread (`noCarrierVoice`, asserting `Runtime.Io.isAffinityNoCarrier`),
  then adopts `selfStdout` twice under a carrier loop and records the detector readings, `loopContext`,
  `firstContext`/`secondContext` (both from `Runtime.Conn.nativeContext?`), and the open-descriptor counts
  around the repeat call (`fdCountFirst`/`fdCountSecond`). Any detector failure is exit 2, never a pass.
* `SS8` — shutdown drain: a carrier task adopts `selfStdout` and queues eight whole sends
  `D8:<seq>:<16-char payload>:END\n` (payload `d<seq>` right-padded with `.` to 16) concurrently, awaits every
  send's completion, then the carrier is stopped and joined. The record names `sends`, `bytesWritten`,
  `completed`, and the shutdown outcome `shutdown=ok|failed|stopped=yes|no`.
-/

open LeanIn

namespace LeanIn.Exe.SelfStdioDriver

private inductive Failure where
  | setup (message : String)
  | scenario (message : String)

private def failureText : Failure → String
  | .setup m => m
  | .scenario m => m

private def finishFailure (caseId : String) : Failure → IO UInt32
  | .setup m => do
      IO.eprintln s!"selfstdio|case={caseId}|setup_error={m}"
      pure 2
  | .scenario m => do
      IO.eprintln s!"selfstdio|case={caseId}|failed={m}"
      pure 1

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then 48 + n else 87 + n)

private def hexBytes (b : ByteArray) : String :=
  b.toList.foldl
    (fun (s : String) (x : UInt8) =>
      s.push (hexDigit (x.toNat / 16)) |>.push (hexDigit (x.toNat % 16)))
    ""

private def padRight (s : String) (width : Nat) (ch : Char) : String :=
  if s.length >= width then s else s ++ String.ofList (List.replicate (width - s.length) ch)

private def yesNo (b : Bool) : String := if b then "yes" else "no"

private def presentAbsent (b : Bool) : String := if b then "present" else "absent"

private def optU64Text : Option UInt64 → String
  | some v => toString v
  | none => "none"

private structure Latch where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Latch.new : IO Latch := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Latch.signal (l : Latch) : IO Unit := do
  l.state.atomically do
    set true
    l.cv.notifyAll

private def Latch.wait (l : Latch) : IO Unit := do
  l.state.atomicallyOnce l.cv (pred := do return (← get)) (k := pure ())

private def streamOf : LeanIn.Net.ConnectedStream IO.Error Runtime.Conn :=
  LeanIn.Net.Pipe.connectedStream

/-! ## SS5 — concurrent writers, whole sends -/

private def ss5Writers : Nat := 4

private def ss5SendsPerWriter : Nat := 8

private def ss5Token (writer seq : Nat) : ByteArray :=
  let payload := padRight s!"p{writer}s{seq}" 16 '.'
  s!"W{writer}:{seq}:{payload}:END\n".toUTF8

private def ss5 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync IO.Error (Array (Array Nat)) := do
    -- Adopt once before the writers run; each writer still reaches the public name, and repeat calls
    -- return the stored connection.
    let _ ← Runtime.selfStdout
    let stream := streamOf
    let mut handles : Array (LeanIn.Task.Task (Except IO.Error (Array Nat))) := #[]
    for k in List.range ss5Writers do
      let body : LeanIn.Task.EAsync IO.Error (Array Nat) := do
        let conn ← Runtime.selfStdout
        let mut order : Array Nat := #[]
        for seq in List.range ss5SendsPerWriter do
          let token := ss5Token k seq
          let n ← stream.write conn token
          if n != token.size then
            throw (.userError
              s!"SS5: writer {k} seq {seq}: short write {n} of {token.size}")
          order := order.push seq
        pure order
      let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn body)
      handles := handles.push h
    let mut orders : Array (Array Nat) := #[]
    for h in handles do
      match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h) with
      | .ok order => orders := orders.push order
      | .error err => throw err
    pure orders
  let result : Except IO.Error (Array (Array Nat)) ←
    try
      Runtime.withCarrierLoop fun lp => Runtime.runOn lp e prog
    catch err =>
      pure (.error (IO.userError (toString err)))
  match result with
  | .error err =>
      IO.eprintln s!"selfstdio|case=SS5|error={err}"
      return 1
  | .ok orders =>
      let mut fields :=
        s!"record:selfstdio|case=SS5|writers={ss5Writers}|sendsPerWriter={ss5SendsPerWriter}" ++
        s!"|totalSends={ss5Writers * ss5SendsPerWriter}"
      let mut completed := 0
      let mut complete := orders.size == ss5Writers
      for i in List.range ss5Writers do
        let order := (orders[i]?).getD (#[] : Array Nat)
        completed := completed + order.size
        if order.toList != List.range ss5SendsPerWriter then complete := false
        fields := fields ++
          s!"|writer{i}Order={String.intercalate "," (order.toList.map toString)}"
      fields := fields ++ s!"|completedSends={completed}|complete={yesNo complete}"
      say fields
      return if complete then 0 else 1

/-! ## SS6 — the parent/child real-stdio pipe pair -/

private def ss6PayloadText : String := "SS6-PARENT-PAYLOAD-0123456789abcdef\n"

private def ss6Payload : ByteArray := ss6PayloadText.toUTF8

private def ss6Parent : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync IO.Error Nat := do
    let conn ← Runtime.selfStdout
    let stream := streamOf
    let n ← stream.write conn ss6Payload
    if n != ss6Payload.size then
      throw (.userError s!"SS6: short write {n} of {ss6Payload.size}")
    let _ ← stream.flush conn
    pure n
  let result : Except IO.Error Nat ←
    try
      Runtime.withCarrierLoop fun lp => Runtime.runOn lp e prog
    catch err =>
      pure (.error (IO.userError (toString err)))
  match result with
  | .error err =>
      IO.eprintln s!"selfstdio|case=SS6|role=parent|error={err}"
      return 1
  | .ok written =>
      say (s!"record:selfstdio|case=SS6|role=parent|sent={hexBytes ss6Payload}" ++
        s!"|sentBytes={ss6Payload.size}|written={written}")
      return if written == ss6Payload.size then 0 else 1

private def ss6Reader : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.EAsync IO.Error (ByteArray × Nat × Bool) := do
    let conn ← Runtime.selfStdin
    let stream := streamOf
    let recvPresent := match stream.recv? with | some _ => true | none => false
    let mut data := ByteArray.empty
    let mut chunks := 0
    let mut go := true
    while go do
      match ← stream.read conn 65536 with
      | some bytes =>
          chunks := chunks + 1
          data := data ++ bytes
      | none => go := false
    pure (data, chunks, recvPresent)
  let result : Except IO.Error (ByteArray × Nat × Bool) ←
    try
      Runtime.withCarrierLoop fun lp => Runtime.runOn lp e prog
    catch err =>
      pure (.error (IO.userError (toString err)))
  match result with
  | .error err =>
      IO.eprintln s!"selfstdio|case=SS6|role=reader|error={err}"
      return 1
  | .ok (data, chunks, recvPresent) =>
      say (s!"record:selfstdio|case=SS6|role=reader|read={hexBytes data}" ++
        s!"|readBytes={data.size}|chunks={chunks}|recvPresent={yesNo recvPresent}")
      return if recvPresent && data.size > 0 then 0 else 1

/-! ## SS7 — lazy-adoption diagnostics through the fd-1 open-file-description state -/

private def parseOctal (s : String) : Option Nat :=
  let cs := s.toList
  if cs.isEmpty then none
  else cs.foldl (fun acc c =>
      match acc with
      | none => none
      | some n =>
          let v := c.toNat
          if v >= 48 && v <= 55 then some (n * 8 + (v - 48)) else none) (some 0)

/-- Read the `flags:` field of `/proc/self/fdinfo/1` through `IO.FS` and parse it as octal. The raw octal
text is kept for the record so both the measured value and its nonblocking bit are visible. -/
private def readFd1Flags : IO (Except String (String × Nat)) := do
  try
    let text ← IO.FS.readFile "/proc/self/fdinfo/1"
    let lines := text.splitOn "\n"
    match lines.find? (fun l => l.startsWith "flags:") with
    | none => pure (.error "no flags: field in /proc/self/fdinfo/1")
    | some line =>
        let rest := (line.drop 6).toString.trimAscii.toString
        let raw := match (rest.splitOn " ").filter (fun p => !p.isEmpty) with
          | first :: _ => first
          | [] => ""
        match parseOctal raw with
        | none => pure (.error s!"flags field [{raw}] is not octal")
        | some flags => pure (.ok (raw, flags))
  catch err =>
    pure (.error s!"could not read /proc/self/fdinfo/1: {err}")

private def hasNonblock (flags : Nat) : Bool :=
  (flags / 2048) % 2 == 1

private def openFdCount : IO (Except String Nat) := do
  try
    let entries ← (⟨"/proc/self/fd"⟩ : System.FilePath).readDir
    pure (.ok entries.size)
  catch err =>
    pure (.error s!"could not read /proc/self/fd: {err}")

private def fdDetectorSetup : String := "detector=proc-self-fdinfo-1-flags"

private def ss7Untouched : IO UInt32 := do
  match ← readFd1Flags with
  | .error msg => finishFailure "SS7" (.setup msg)
  | .ok (beforeText, beforeFlags) =>
      match ← readFd1Flags with
      | .error msg => finishFailure "SS7" (.setup msg)
      | .ok (afterText, afterFlags) =>
          let beforeNB := hasNonblock beforeFlags
          let afterNB := hasNonblock afterFlags
          let ok := !beforeNB && !afterNB && beforeFlags == afterFlags
          say (s!"record:selfstdio|case=SS7|variant=untouched|{fdDetectorSetup}" ++
            s!"|flagsBefore={beforeText}|flagsAfter={afterText}" ++
            s!"|nonblockBefore={presentAbsent beforeNB}|nonblockAfter={presentAbsent afterNB}" ++
            s!"|touched=no")
          return if ok then 0 else 1

/-- The no-carrier refusal diagnostic: stepping `selfStdout` on the main thread, which owns no registered
carrier loop, must settle at once with the affinity no-carrier refusal and `isAffinityNoCarrier` must hold. -/
private def probeNoCarrier : IO (Except String Bool) := do
  try
    let cancel ← LeanIn.Task.Cancel.new
    let ctx := LeanIn.Task.Ctx.unbound cancel (fun _ => pure ())
    let verdict ← IO.mkRef (none : Option (Except IO.Error Runtime.Conn))
    Runtime.selfStdout.step (fun r _ => verdict.set (some r)) ctx
    match ← verdict.get with
    | some (.error err) => pure (.ok (Runtime.Io.isAffinityNoCarrier err))
    | some (.ok _) => pure (.error "selfStdout completed on a thread with no carrier loop")
    | none => pure (.error "selfStdout did not settle synchronously on a thread with no carrier loop")
  catch err =>
    pure (.error s!"no-carrier probe threw: {err}")

private def ss7Adopted : IO UInt32 := do
  match ← probeNoCarrier with
  | .error msg => finishFailure "SS7" (.scenario msg)
  | .ok noCarrierVoice =>
      match ← readFd1Flags with
      | .error msg => finishFailure "SS7" (.setup msg)
      | .ok (beforeText, beforeFlags) =>
          let beforeNB := hasNonblock beforeFlags
          let e ← Sched.Executor.new LeanIn.Task.Item 256 1
          let prog :
              LeanIn.Task.EAsync IO.Error (Except Failure (Option UInt64 × Option UInt64 × Nat × Nat)) := do
            try
              let first ← Runtime.selfStdout
              let firstCtx ← monadLift (Runtime.Conn.nativeContext? first)
              match ← monadLift (openFdCount : IO (Except String Nat)) with
              | .error msg => pure (.error (.setup msg))
              | .ok fdFirst =>
                  let second ← Runtime.selfStdout
                  let secondCtx ← monadLift (Runtime.Conn.nativeContext? second)
                  match ← monadLift (openFdCount : IO (Except String Nat)) with
                  | .error msg => pure (.error (.setup msg))
                  | .ok fdSecond => pure (.ok (firstCtx, secondCtx, fdFirst, fdSecond))
            catch err =>
              pure (.error (.scenario s!"selfStdout adoption failed: {err}"))
          let outcome : Except Failure (Option UInt64 × Option UInt64 × Nat × Nat × UInt64) ←
            try
              Runtime.withCarrierLoop fun lp => do
                match ← Runtime.runOn lp e prog with
                | .error err => pure (.error (.scenario s!"carrier run failed: {err}"))
                | .ok (.error fail) => pure (.error fail)
                | .ok (.ok (firstCtx, secondCtx, fdFirst, fdSecond)) =>
                    pure (.ok (firstCtx, secondCtx, fdFirst, fdSecond, lp.nativeHandle))
            catch err =>
              pure (.error (.setup s!"carrier loop setup or shutdown failed: {err}"))
          match outcome with
          | .error fail => finishFailure "SS7" fail
          | .ok (firstCtx, secondCtx, fdFirst, fdSecond, loopHandle) =>
              match ← readFd1Flags with
              | .error msg => finishFailure "SS7" (.setup msg)
              | .ok (afterText, afterFlags) =>
                  let afterNB := hasNonblock afterFlags
                  let sameContext := firstCtx.isSome && firstCtx == secondCtx
                  let sameFdCount := fdFirst == fdSecond
                  let ok := noCarrierVoice && sameContext && sameFdCount &&
                    !beforeNB && afterNB
                  say (s!"record:selfstdio|case=SS7|variant=adopted|{fdDetectorSetup}" ++
                    s!"|flagsBefore={beforeText}|flagsAfter={afterText}" ++
                    s!"|nonblockBefore={presentAbsent beforeNB}|nonblockAfter={presentAbsent afterNB}" ++
                    s!"|noCarrierVoice={yesNo noCarrierVoice}" ++
                    s!"|loopContext={loopHandle}|firstContext={optU64Text firstCtx}" ++
                    s!"|secondContext={optU64Text secondCtx}|sameContext={yesNo sameContext}" ++
                    s!"|fdCountFirst={fdFirst}|fdCountSecond={fdSecond}" ++
                    s!"|sameFdCount={yesNo sameFdCount}")
                  return if ok then 0 else 1

/-! ## SS8 — queued sends settle before the carrier shuts down -/

private def ss8Sends : Nat := 8

private def ss8Token (seq : Nat) : ByteArray :=
  let payload := padRight s!"d{seq}" 16 '.'
  s!"D8:{seq}:{payload}:END\n".toUTF8

private def ss8ExpectedBytes : Nat :=
  (List.range ss8Sends).foldl (fun acc seq => acc + (ss8Token seq).size) 0

private def ss8 : IO UInt32 := do
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ←
    try
      Runtime.startCarriers e 1
    catch err =>
      IO.eprintln s!"selfstdio|case=SS8|setup_error={err}"
      return 2
  let resultRef ← IO.mkRef (none : Option (Except String (Nat × Nat)))
  let done ← Latch.new
  let sendAll : LeanIn.Task.EAsync IO.Error (Nat × Nat) := do
    let conn ← Runtime.selfStdout
    let stream := streamOf
    let mut handles : Array (LeanIn.Task.Task (Except IO.Error Nat)) := #[]
    for seq in List.range ss8Sends do
      let token := ss8Token seq
      let body : LeanIn.Task.EAsync IO.Error Nat := do
        let n ← stream.write conn token
        if n != token.size then
          throw (.userError
            s!"SS8: seq {seq}: short write {n} of {token.size}")
        pure n
      let h ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn body)
      handles := handles.push h
    let mut total := 0
    let mut count := 0
    for h in handles do
      match ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.await h) with
      | .ok n =>
          total := total + n
          count := count + 1
      | .error err => throw err
    pure (count, total)
  let root : LeanIn.Task.EAsync IO.Error Unit :=
    ⟨fun k ctx => sendAll.step (fun r ctx' => do
        match r with
        | .ok (count, total) => resultRef.set (some (.ok (count, total)))
        | .error err => resultRef.set (some (.error (toString err)))
        done.signal
        k (.ok ()) ctx') ctx⟩
  let spawned ←
    try
      let _ ← Runtime.spawnShared e root
      pure (none : Option String)
    catch err =>
      resultRef.set (some (.error (toString err)))
      done.signal
      pure (some (toString err))
  unless spawned.isSome do
    done.wait
  let result := (← resultRef.get).getD (.error "the root sends recorded no result")
  let mut shutdownError : Option String := none
  try
    Runtime.Carriers.stop carriers
    Runtime.Carriers.join carriers
  catch err =>
    shutdownError := some (toString err)
  try
    Runtime.Io.stop
  catch err =>
    if shutdownError.isNone then shutdownError := some (toString err)
  match result, shutdownError with
  | .ok (count, total), none =>
      let complete := count == ss8Sends && total == ss8ExpectedBytes
      say (s!"record:selfstdio|case=SS8|sends={ss8Sends}|bytesWritten={total}" ++
        s!"|completed={count}|expectedBytes={ss8ExpectedBytes}" ++
        s!"|shutdown=ok|stopped=yes")
      return if complete then 0 else 1
  | .ok (count, total), some msg =>
      say (s!"record:selfstdio|case=SS8|sends={ss8Sends}|bytesWritten={total}" ++
        s!"|completed={count}|expectedBytes={ss8ExpectedBytes}" ++
        s!"|shutdown=failed|stopped=no")
      IO.eprintln s!"selfstdio|case=SS8|shutdown_error={msg}"
      return 1
  | .error msg, shutdownErr =>
      IO.eprintln s!"selfstdio|case=SS8|failed={msg}"
      match shutdownErr with
      | some e => IO.eprintln s!"selfstdio|case=SS8|shutdown_error={e}"
      | none => pure ()
      return 1

/-- Entry point for the `--self-stdio` controls arm. -/
def run (args : List String) : IO UInt32 := do
  let code ← match args with
    | ["SS5"] => ss5
    | ["SS6"] => ss6Parent
    | ["SS6-read"] => ss6Reader
    | ["SS7"] => ss7Untouched
    | ["SS7", "untouched"] => ss7Untouched
    | ["SS7", "adopted"] => ss7Adopted
    | ["SS8"] => ss8
    | _ =>
        IO.eprintln
          "usage: controls --self-stdio <SS5|SS6|SS7|SS8> [SS7 untouched|adopted] (SS6-read is the SS6 reader side)"
        pure 2
  try
    Runtime.Io.stop
  catch _ => pure ()
  pure code

end LeanIn.Exe.SelfStdioDriver

end
